// Part of core/host/m32run.cpp: `m32run IMAGE --import-cases [write] FILE`,
// what the bridge answers for each import the loop answers itself, on a
// corpus of inputs.
//
// The imports whose whole answer is the guest's registers and memory -- libm,
// the OSAtomic family, the C string and memory functions that write, the
// libgcc helpers the loop's own table lacked, std::string::compare -- were
// answered by arms of LibcBridge::call, and are answered by one body in Rust
// now (rust/crates/ios32-interpreter/src/imports.rs). Before the arms were
// deleted this wrote what they answered on the cases below into FILE: a line
// a case, its registers and stack word in, and out whether it answered, the
// four registers and the FNV-1a of the scratch the case ran over. That file is
// rust/crates/ios32-interpreter/src/import_cases.txt, which the crate's tests
// hold the Rust to; without `write` this replays FILE through the bridge's
// own door -- LibcBridge::call by name, which is the C ABI into the same Rust
// -- and says every line that answers otherwise.
//
// The scratch is laid out the same way for every case, by layout() below and
// by the Rust test's copy of it: a xorshift fill, then strings, std::strings,
// cells and buffers at fixed places, one string running to the last byte of
// the region unterminated. Pointers are taken from those places and from
// addresses that are not mapped: zero, the null page, the poison word a null
// object's member reads as, and the first byte past the region.
namespace importcases {

constexpr uint32_t kBase = 0xB3000000u, kSpan = 0x4000u;
constexpr uint32_t kSp = kBase + 0x3000u;
constexpr uint32_t kPast = kBase + kSpan;

// Where the layout puts things; the Rust test has the same numbers.
constexpr uint32_t kS0 = kBase + 0x100, kS1 = kBase + 0x140, kS2 = kBase + 0x180,
                   kS3 = kBase + 0x1c0, kS4 = kBase + 0x200, kS5 = kBase + 0x240,
                   kS6 = kBase + 0x280, kTail = kBase + kSpan - 5;
constexpr uint32_t kD0 = kBase + 0x1000, kDEnd = kBase + kSpan - 13;
constexpr uint32_t kReps = kBase + 0x1800;  // std::string representations, 0x40 apart
constexpr uint32_t kObjs = kBase + 0x1c00;  // the objects that point at them, 4 apart
constexpr uint32_t kCells = kBase + 0x2000, kPattern = kBase + 0x2100, kOut = kBase + 0x2200;

inline uint32_t fnv(const uint8_t* p, size_t n) {
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < n; ++i) h = (h ^ p[i]) * 16777619u;
    return h;
}

// The scratch every case starts from.
inline void layout(uint8_t* m) {
    uint64_t seed = 0x9E3779B97F4A7C15ull;
    for (uint32_t i = 0; i < kSpan; ++i) {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        m[i] = static_cast<uint8_t>(seed >> 56);
    }
    auto put = [&](uint32_t at, const char* s, size_t n) { memcpy(m + (at - kBase), s, n); };
    auto word = [&](uint32_t at, uint32_t v) { memcpy(m + (at - kBase), &v, 4); };
    put(kS0, "libSystem/CoreFoundation/32", 28);
    put(kS1, "libSystem/CoreFoundation/64", 28);
    put(kS2, "", 1);
    put(kS3, "Hello, World! hello", 20);
    put(kS4, "World", 6);
    put(kS5, "abc\0def", 8);
    put(kS6, "HELLO, WORLD! HELLO", 20);
    put(kTail, "tail!", 5);  // to the region's last byte, with no terminator
    put(kD0, "prefix-", 8);
    put(kDEnd, "end", 4);
    // libstdc++'s representation: length, capacity, reference count, then
    // the characters and a terminator; the object holds the characters'
    // address.
    const struct { const char* s; uint32_t n; } reps[] = {
        {"apple", 5}, {"apples", 6}, {"app\0le", 6}, {"banana", 6}, {"", 0}, {"apple", 5},
    };
    for (uint32_t k = 0; k < 6; ++k) {
        const uint32_t rep = kReps + k * 0x40;
        word(rep, reps[k].n);
        word(rep + 4, reps[k].n);
        word(rep + 8, 0);
        put(rep + 12, reps[k].s, reps[k].n);
        m[rep + 12 + reps[k].n - kBase] = 0;
        word(kObjs + k * 4, rep + 12);
    }
    word(kObjs + 6 * 4, 0x10);           // characters below the header's room
    word(kObjs + 7 * 4, kPast + 0x100);  // characters that are not mapped
    // A length past the region.
    word(kReps + 6 * 0x40, 0x10000000u);
    word(kObjs + 8 * 4, kReps + 6 * 0x40 + 12);
    word(kCells + 0, 5);
    word(kCells + 4, 0xFFFFFFFFu);
    word(kCells + 8, 0x80000000u);
    word(kCells + 12, 0x0F0F00F0u);
    word(kCells + 16, 0xFFFFFFFFu);  // a 64-bit cell, eight-aligned: 0x00000001FFFFFFFF
    word(kCells + 20, 1);
    word(kCells + 28, 0xFFFFFFFEu);  // and one only four-aligned: 0x00000000FFFFFFFE
    word(kCells + 32, 0);
    for (uint32_t i = 0; i < 16; ++i) m[kPattern - kBase + i] = static_cast<uint8_t>(0x10 + i);
}

struct Case {
    std::string sym;
    uint32_t r[4];
    uint32_t s0;
};

// The registers a case does not set hold these, so that a register an answer
// should have left alone is seen to have been.
constexpr uint32_t kMarker[5] = {0xA0A0A0A0u, 0xA1A1A1A1u, 0xA2A2A2A2u, 0xA3A3A3A3u, 0xA4A4A4A4u};

inline std::vector<Case> cases() {
    std::vector<Case> out;
    auto add = [&](const char* sym, uint32_t r0, uint32_t r1 = kMarker[1], uint32_t r2 = kMarker[2],
                   uint32_t r3 = kMarker[3], uint32_t s0 = kMarker[4]) {
        out.push_back({sym, {r0, r1, r2, r3}, s0});
    };
    // Singles: signed zeros, ones, a subnormal, the ends of the range, the
    // infinities, quiet, signalling and negative NaNs, the edges of exp and of
    // the integer conversions, halves for the rounding, a large argument for
    // the trigonometry.
    const uint32_t f[] = {
        0x00000000, 0x80000000, 0x3f800000, 0xbf800000, 0x40490fdb, 0x807fffff,
        0x7f7fffff, 0x7f800000, 0xff800000, 0x7fc00000, 0x7f800001, 0xffc00001,
        0x42b17218, 0xc2ce0000, 0x5f800000, 0xcf000000, 0x40200000, 0xbfc00000,
        0x49742400, 0x3dcccccd,
    };
    const uint64_t d[] = {
        0x0000000000000000ull, 0x8000000000000000ull, 0x3ff0000000000000ull, 0xbff0000000000000ull,
        0x400921fb54442d18ull, 0x800fffffffffffffull, 0x7fefffffffffffffull, 0x7ff0000000000000ull,
        0xfff0000000000000ull, 0x7ff8000000000000ull, 0x7ff0000000000001ull, 0xfff8000000000001ull,
        0x40862e42fefa39efull, 0xc0874385446d71c3ull, 0x43f0000000000000ull, 0xc3e0000000000000ull,
        0x4004000000000000ull, 0xbff8000000000000ull, 0x412e848000000000ull, 0x3fb999999999999aull,
    };
    const size_t nf = sizeof f / sizeof f[0], nd = sizeof d / sizeof d[0];
    for (const char* s : {"_sinf", "_cosf", "_tanf", "_asinf", "_acosf", "_atanf", "_expf", "_exp2f",
                          "_logf", "_log2f", "_sqrtf", "_fabsf", "_floorf", "_ceilf", "_roundf", "_truncf",
                          "_log10f", "_lroundf", "_llroundf", "___fixsfdi", "___fixunssfdi"})
        for (uint32_t x : f) add(s, x);
    // Pairs of six, each first against each second.
    const size_t pick[6] = {0, 2, 4, 7, 9, 15};
    for (const char* s : {"_fmaxf", "_fminf", "_fmodf", "_hypotf", "_atan2f", "_powf"})
        for (size_t i : pick)
            for (size_t j : pick) add(s, f[i], f[(j + 1) % nf]);
    for (const char* s : {"_sin", "_cos", "_tan", "_floor", "_ceil", "_round", "_fabs", "_sqrt", "_log",
                          "_exp", "_exp2", "_asin", "_acos", "_atan", "_sinh", "_cosh", "_tanh", "_log10",
                          "_log2", "_trunc", "_rint", "_cbrt", "_lround", "_llround", "___fixdfdi"})
        for (uint64_t x : d) add(s, uint32_t(x), uint32_t(x >> 32));
    for (const char* s : {"_fmax", "_fmin", "_fdim", "_copysign", "_pow", "_fmod", "_hypot", "_atan2"})
        for (size_t i : pick)
            for (size_t j : pick) {
                const uint64_t x = d[i], y = d[(j + 1) % nd];
                add(s, uint32_t(x), uint32_t(x >> 32), uint32_t(y), uint32_t(y >> 32));
            }
    for (size_t i : pick)
        for (uint32_t e : {0u, 1u, 0xFFFFFFFFu, 1100u, 0xFFFFFB00u, 0x80000000u})
            add("_ldexp", uint32_t(d[i]), uint32_t(d[i] >> 32), e);
    for (uint32_t at : {kOut, 0u})
        for (size_t i = 0; i < 8; ++i) {
            add("_modf", uint32_t(d[i * 2 + 1]), uint32_t(d[i * 2 + 1] >> 32), at);
            add("_modff", f[i * 2 + 1], at);
        }
    // libm the generated bridges answered under the host's FPCR, until an
    // iPhone's answers moved it into the library (imports/libm.rs). Their
    // lines were written by the library's own answers, not by an arm here.
    for (const char* s : {"_cbrtf", "_tanhf", "_coshf"})
        for (uint32_t x : f) add(s, x);
    for (const char* s : {"_nearbyint", "_lrint", "_llrint", "_erf", "_log1p", "_lgamma", "_tgamma"})
        for (uint64_t x : d) add(s, uint32_t(x), uint32_t(x >> 32));
    for (uint32_t at : {kOut, 0u})
        for (size_t i = 0; i < 8; ++i) {
            add("_frexp", uint32_t(d[i * 2 + 1]), uint32_t(d[i * 2 + 1] >> 32), at);
            add("_frexpf", f[i * 2 + 1], at);
        }
    const uint32_t ints[] = {0, 1, 0xFFFFFFFFu, 0x80000000u, 0x7FFFFFFFu, 0xFFFFFFF9u};
    for (uint32_t x : ints) {
        add("_abs", x);
        add("_labs", x);
        add("_llabs", x, x);
        add("_imaxabs", 0, x);
        add("___floatdisf", x ^ 0x5A5A5A5Au, x);
        add("___floatundisf", x, x ^ 0x5A5A5A5Au);
        for (uint32_t y : ints) {
            add("___cmpdi2", x, y, y, x);
            add("___ucmpdi2", x, x, y, y);
        }
    }
    for (uint32_t at : {kOut + 0x10, 0u, kPast - 4, kPast})
        for (uint32_t x : {7u, 0xFFFFFFF9u, 0x80000000u})
            for (uint32_t y : {2u, 0xFFFFFFFFu, 0u}) {
                add("_div", at, x, y);
                add("_ldiv", at, x, y);
                add("___divmodsi4", x, y, at);
                add("___udivmodsi4", x, y, at);
            }
    // The atomics, on cells that are there, a cell past the region, and the
    // null page.
    for (uint32_t c : {kCells, kCells + 4, kCells + 8, kPast, 0u}) {
        for (uint32_t v : {1u, 0x80000000u})
            for (const char* s : {"_OSAtomicAdd32", "_OSAtomicAdd32Barrier", "_OSAtomicOr32",
                                  "_OSAtomicOr32Barrier", "_OSAtomicAnd32", "_OSAtomicAnd32Barrier",
                                  "_OSAtomicXor32", "_OSAtomicXor32Barrier", "_OSAtomicOr32Orig",
                                  "_OSAtomicOr32OrigBarrier", "_OSAtomicAnd32Orig",
                                  "_OSAtomicAnd32OrigBarrier", "_OSAtomicXor32Orig",
                                  "_OSAtomicXor32OrigBarrier"})
                add(s, v, c);
        for (const char* s : {"_OSAtomicIncrement32", "_OSAtomicIncrement32Barrier",
                              "_OSAtomicDecrement32", "_OSAtomicDecrement32Barrier"})
            add(s, c);
        for (const char* s : {"_OSAtomicCompareAndSwap32", "_OSAtomicCompareAndSwap32Barrier",
                              "_OSAtomicCompareAndSwapInt", "_OSAtomicCompareAndSwapIntBarrier",
                              "_OSAtomicCompareAndSwapLong", "_OSAtomicCompareAndSwapLongBarrier",
                              "_OSAtomicCompareAndSwapPtr", "_OSAtomicCompareAndSwapPtrBarrier"}) {
            add(s, 5, 9, c);
            add(s, 0xFFFFFFFFu, 0, c);
        }
        for (uint32_t bit : {0u, 9u, 200u}) {
            add("_OSAtomicTestAndSet", bit, c);
            add("_OSAtomicTestAndSetBarrier", bit, c);
            add("_OSAtomicTestAndClear", bit, c);
            add("_OSAtomicTestAndClearBarrier", bit, c);
        }
    }
    for (uint32_t c : {kCells + 16, kCells + 28, kPast, 0u}) {
        add("_OSAtomicAdd64", 5, 0, c);
        add("_OSAtomicAdd64Barrier", 0xFFFFFFFFu, 0xFFFFFFFFu, c);
        add("_OSAtomicIncrement64", c);
        add("_OSAtomicIncrement64Barrier", c);
        add("_OSAtomicDecrement64", c);
        add("_OSAtomicDecrement64Barrier", c);
        add("_OSAtomicCompareAndSwap64", 0xFFFFFFFFu, 1, 7, 0, c);
        add("_OSAtomicCompareAndSwap64Barrier", 0xFFFFFFFEu, 0, 9, 9, c);
        add("_OSAtomicCompareAndSwap64", 1, 1, 7, 0, c);
    }
    add("_OSMemoryBarrier", 0x12345678u);
    // The strings, from the layout's and from pointers that are not mapped.
    const uint32_t strs[] = {kS0, kS2, kS3, kS5, kTail, kS3 + 7, 0u, 1u, kPast};
    for (uint32_t dst : {kD0, kDEnd, kDEnd + 4, 0u})
        for (uint32_t src : {kS0, kS2, kS3, kS5, kTail, 0u, kPast}) {
            add("_strcpy", dst, src);
            add("___strcpy_chk", dst, src, 0x40);
            add("_strcat", dst, src);
            add("___strcat_chk", dst, src, 4);
            for (uint32_t n : {0u, 8u, 0xFFFFFFFFu}) {
                add("_strncpy", dst, src, n);
                add("_strncat", dst, src, n);
            }
            add("___strncpy_chk", dst, src, 5, 0x40);
            add("___strncat_chk", dst, src, 5, 0x40);
        }
    for (uint32_t h : strs) {
        for (uint32_t c : {0u, uint32_t('l'), uint32_t('L'), 0x16Cu, uint32_t('!')}) {
            add("_strchr", h, c);
            add("_strrchr", h, c);
        }
        for (uint32_t n : {kS2, kS4, kS6, kTail, 0u, kPast}) {
            add("_strstr", h, n);
            add("_strcasecmp", h, n);
            add("_strncasecmp", h, n, 5);
            add("_strncasecmp", h, n, 0xFFFFFFFFu);
        }
        for (uint32_t c : {0u, uint32_t('l'), 0x16Cu})
            for (uint32_t n : {0u, 5u, 0x4000u, 0xFFFFFFFFu}) add("_memchr", h, c, n);
    }
    for (uint32_t dst : {kD0, kDEnd, 0u})
        for (uint32_t pat : {kPattern, kPast, 0u})
            for (uint32_t n : {0u, 37u})
                for (const char* s : {"_memset_pattern4", "_memset_pattern8", "_memset_pattern16"})
                    add(s, dst, pat, n);
    // std::string::compare, object against object and object against a C
    // string; and objects that are not there.
    for (uint32_t k = 0; k < 9; ++k) {
        for (uint32_t j = 0; j < 9; ++j) add("__ZNKSs7compareERKSs", kObjs + k * 4, kObjs + j * 4);
        for (uint32_t s : {kS0, kS2, kS5, kTail, 0u, kPast}) add("__ZNKSs7compareEPKc", kObjs + k * 4, s);
        add("__ZNKSs7compareERKSs", kObjs + k * 4, 0);
        add("__ZNKSs7compareERKSs", 0, kObjs + k * 4);
        add("__ZNKSs7compareERKSs", kPast, kObjs + k * 4);
    }
    // gettimeofday with nowhere to put the time: the answer and nothing else.
    add("_gettimeofday", 0, 0);
    return out;
}

// A case and what it came to, in one line: the name, the registers and the
// stack word in, then whether it was answered, the registers and the FNV-1a of
// the scratch after. A register in that a case did not set is `-`, one out
// that is as it went in is `=`, and scratch that is as the layout made it `=`.
inline std::string line(const Case& c, bool ok, const uint32_t* r, uint32_t digest, uint32_t pristine) {
    std::string text = c.sym;
    char buf[16];
    const uint32_t in[5] = {c.r[0], c.r[1], c.r[2], c.r[3], c.s0};
    for (int k = 0; k < 5; ++k) {
        if (in[k] == kMarker[k]) {
            text += " -";
        } else {
            snprintf(buf, sizeof buf, " %x", in[k]);
            text += buf;
        }
    }
    text += ok ? " : ok" : " : no";
    for (int k = 0; k < 4; ++k) {
        if (r[k] == in[k]) {
            text += " =";
        } else {
            snprintf(buf, sizeof buf, " %x", r[k]);
            text += buf;
        }
    }
    if (digest == pristine) {
        text += " =";
    } else {
        snprintf(buf, sizeof buf, " %x", digest);
        text += buf;
    }
    return text;
}

// One line read back: the case it is.
inline bool parse(const std::string& text, Case* c) {
    std::vector<std::string> words;
    for (size_t at = 0; at < text.size();) {
        const size_t sp = text.find(' ', at);
        words.push_back(text.substr(at, sp == std::string::npos ? std::string::npos : sp - at));
        if (sp == std::string::npos) break;
        at = sp + 1;
    }
    if (words.size() != 13 || words[6] != ":") return false;
    c->sym = words[0];
    uint32_t in[5];
    for (int k = 0; k < 5; ++k)
        in[k] = words[1 + k] == "-" ? kMarker[k]
                                    : static_cast<uint32_t>(strtoul(words[1 + k].c_str(), nullptr, 16));
    for (int k = 0; k < 4; ++k) c->r[k] = in[k];
    c->s0 = in[4];
    return true;
}

inline int run(ObjCBridge& bridge, GuestMemory& memory, const Image& img, Loader& loader, bool write,
               const std::string& path) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    if (memory.regionEnd(kBase) != kPast || memory.regionEnd(kPast) > kPast || memory.regionEnd(kBase - 1) > kBase - 1) {
        fprintf(stderr, "m32run: --import-cases wants %#x..%#x alone, and the run it is in ends at %#x\n",
                kBase, kPast, memory.regionEnd(kBase));
        return 1;
    }
    std::vector<uint8_t> pristine(kSpan);
    layout(pristine.data());
    Interpreter probe(img, memory, loader);
    probe.setUseRecompiler(false);
    // The digest of the scratch as the case found it, stack word and all, is
    // `before`: what the line says `=` for.
    auto once = [&](const Case& c, uint32_t* r, uint32_t* digest, uint32_t* before) {
        memcpy(memory.host(kBase), pristine.data(), kSpan);
        for (int k = 0; k < 4; ++k) probe.cpu().r[k] = c.r[k];
        memory.write<uint32_t>(kSp, c.s0);
        *before = fnv(memory.host(kBase), kSpan);
        probe.cpu().sp() = kSp;
        probe.cpu().lr() = kReturnSentinel;
        std::string why;
        const bool ok = bridge.libc().call(c.sym, probe, bridge, &why);
        for (int k = 0; k < 4; ++k) r[k] = probe.cpu().r[k];
        *digest = fnv(memory.host(kBase), kSpan);
        return ok;
    };
    if (write) {
        FILE* out = fopen(path.c_str(), "w");
        if (!out) {
            fprintf(stderr, "m32run: cannot write %s\n", path.c_str());
            return 1;
        }
        fprintf(out, "# What LibcBridge::call answered, before these imports moved to Rust: m32run --import-cases write.\n");
        size_t n = 0;
        for (const Case& c : cases()) {
            uint32_t r[4], digest = 0, before = 0;
            const bool ok = once(c, r, &digest, &before);
            fprintf(out, "%s\n", line(c, ok, r, digest, before).c_str());
            ++n;
        }
        fclose(out);
        printf("  %zu cases written to %s\n", n, path.c_str());
        return 0;
    }
    FILE* in = fopen(path.c_str(), "r");
    if (!in) {
        fprintf(stderr, "m32run: cannot read %s\n", path.c_str());
        return 1;
    }
    char text[512];
    size_t n = 0, differ = 0;
    while (fgets(text, sizeof text, in)) {
        std::string expected(text);
        while (!expected.empty() && (expected.back() == '\n' || expected.back() == '\r')) expected.pop_back();
        Case c;
        if (expected.empty() || expected[0] == '#' || !parse(expected, &c)) continue;
        uint32_t r[4], digest = 0, before = 0;
        const bool ok = once(c, r, &digest, &before);
        ++n;
        const std::string got = line(c, ok, r, digest, before);
        if (got != expected && ++differ <= 20) printf("  differs: %s\n        was %s\n", got.c_str(), expected.c_str());
    }
    fclose(in);
    printf("  %zu cases, %zu answered otherwise than the record\n", n, differ);
    return differ ? 1 : 0;
}

}  // namespace importcases
