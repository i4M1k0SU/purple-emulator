// Checks ios32::decodePvrtc, the decoder a PVRTC texture goes through when
// Metal will not make it.
//
//   pvrtc_check metal    against the GPU: the same bytes made into a Metal
//                        PVRTC texture, every mip level drawn into an RGBA8
//                        one and read back, and the two compared texel by
//                        texel. Metal makes only square textures, so this is
//                        what says the colours, the modulation modes, the
//                        interpolation and the block order are right.
//   pvrtc_check shapes   the decoder alone, on the shapes Metal refuses: a
//                        level that is not square must come out as the corner
//                        of the square one that repeats it, and a block's
//                        colour must reach the texels across the edge.
//
// Both of those go through ios32::decodePvrtc as a texture upload does. The
// decoder is in Rust (rust/crates/ios32-pvrtc) and is the only one. While the
// C++ it was written from stood beside it, `diff` held the two to each other
// byte for byte: every power-of-two shape up to 1024 a side in all four
// formats, and what both must refuse. What `diff` asked is held to a record
// now, by the one decoder:
//
//   pvrtc_check frozen record      the record: a line a chunk of diff's
//                                  cases, with how many they are, a digest
//                                  of what they were asked and a digest of
//                                  what was answered (tests/frozen/pvrtc.txt)
//   pvrtc_check frozen FILE        the same run held to the record at FILE:
//                                  status 1 and the line's name for each
//                                  that is not the record's
//   pvrtc_check frozen list NAME   the cases of one line, one a line
//   pvrtc_check frozen -           levels from stdin, which is how a corpus
//                                  of real textures is put through the
//                                  decoder (tools/compat/pvrtc_corpus_diff.py):
//                                  a level is four little-endian 32-bit words
//                                  -- format, width, height, byte count --
//                                  and then its bytes,
//                                  answered with one line: how many, and a
//                                  digest of every answer in order
//
// `--tamper answer|input` after `frozen` spoils one case of every hundred,
// its decoded bytes or the bytes it is decoded from, which is how the record
// is shown to notice: see core/host/frozen.h.
//
// Any 64 bits are a valid block, so the textures are a fixed pseudo-random
// stream: every mode and both kinds of colour turn up within a few blocks.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "../core/host/frozen.h"
#include "ios32/pvrtc_decode.h"

namespace {

struct Stream {
    uint64_t s;
    uint8_t byte() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return uint8_t(s >> 24);
    }
};

std::vector<uint8_t> noise(size_t n, uint64_t seed) {
    Stream r{seed * 0x9E3779B97F4A7C15ull + 1};
    std::vector<uint8_t> v(n);
    for (auto& b : v) b = r.byte();
    return v;
}

const char* name(uint32_t f) {
    static const char* const names[] = {"RGB 4bpp", "RGB 2bpp", "RGBA 4bpp", "RGBA 2bpp"};
    return names[f - 0x8C00];
}

static NSString* const kShader =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct V { float4 p [[position]]; };\n"
     "vertex V vs(uint i [[vertex_id]]) {\n"
     "    V o; o.p = float4(float(i & 1) * 4.0 - 1.0, float(i >> 1) * 4.0 - 1.0, 0.0, 1.0);\n"
     "    return o;\n"
     "}\n"
     "fragment float4 fs(V in [[stage_in]], texture2d<float> t, constant uint& lod [[buffer(0)]]) {\n"
     "    return t.read(uint2(in.p.xy), lod);\n"
     "}\n";

int againstMetal() {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("no Metal device\n");
            return 2;
        }
        if (![dev supportsFamily:MTLGPUFamilyApple1]) {
            printf("this GPU has no PVRTC: %s\n", dev.name.UTF8String);
            return 2;
        }
        NSError* err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kShader options:nil error:&err];
        if (!lib) {
            printf("shader: %s\n", err.localizedDescription.UTF8String);
            return 2;
        }
        MTLRenderPipelineDescriptor* pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipe) {
            printf("pipeline: %s\n", err.localizedDescription.UTF8String);
            return 2;
        }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        const MTLPixelFormat formats[4] = {MTLPixelFormatPVRTC_RGB_4BPP, MTLPixelFormatPVRTC_RGB_2BPP,
                                           MTLPixelFormatPVRTC_RGBA_4BPP,
                                           MTLPixelFormatPVRTC_RGBA_2BPP};
        int worst_of_all = 0;
        for (uint32_t f = 0x8C00; f <= 0x8C03; ++f) {
            int worst = 0;
            size_t texels = 0, differing = 0, levels = 0;
            for (int side = 8; side <= 128; side *= 2) {
                MTLTextureDescriptor* d =
                    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[f - 0x8C00]
                                                                       width:side
                                                                      height:side
                                                                   mipmapped:YES];
                d.usage = MTLTextureUsageShaderRead;
                id<MTLTexture> tex = [dev newTextureWithDescriptor:d];
                if (!tex) {
                    printf("Metal made no %s texture of %d\n", name(f), side);
                    return 2;
                }
                for (int level = 0, s = side; s >= 1; ++level, s /= 2) {
                    const std::vector<uint8_t> bytes =
                        noise(ios32::pvrtcLevelBytes(f, s, s), f * 4096 + side * 16 + level);
                    [tex replaceRegion:MTLRegionMake2D(0, 0, s, s)
                           mipmapLevel:level
                                 slice:0
                             withBytes:bytes.data()
                           bytesPerRow:0
                         bytesPerImage:0];
                    std::vector<uint8_t> mine;
                    if (!ios32::decodePvrtc(f, s, s, bytes.data(), bytes.size(), &mine)) {
                        printf("the decoder refused %s %dx%d\n", name(f), s, s);
                        return 1;
                    }
                    MTLTextureDescriptor* od =
                        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                           width:s
                                                                          height:s
                                                                       mipmapped:NO];
                    od.usage = MTLTextureUsageRenderTarget;
                    od.storageMode = MTLStorageModeShared;
                    id<MTLTexture> out = [dev newTextureWithDescriptor:od];
                    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = out;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                    [enc setRenderPipelineState:pipe];
                    [enc setFragmentTexture:tex atIndex:0];
                    const uint32_t lod = uint32_t(level);
                    [enc setFragmentBytes:&lod length:sizeof lod atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                    std::vector<uint8_t> theirs(size_t(s) * s * 4);
                    [out getBytes:theirs.data()
                      bytesPerRow:NSUInteger(s) * 4
                       fromRegion:MTLRegionMake2D(0, 0, s, s)
                      mipmapLevel:0];
                    int level_worst = 0;
                    for (size_t i = 0; i < theirs.size(); i += 4) {
                        int here = 0;
                        for (int c = 0; c < 4; ++c) {
                            const int diff = abs(int(theirs[i + c]) - int(mine[i + c]));
                            if (diff > here) here = diff;
                        }
                        if (here) ++differing;
                        if (here > level_worst) level_worst = here;
                    }
                    if (getenv("PVRTC_CHECK_VERBOSE"))
                        printf("    %s %dx%d level %d: worst %d\n", name(f), side, side, level,
                               level_worst);
                    if (level_worst > worst) worst = level_worst;
                    texels += theirs.size() / 4;
                    ++levels;
                }
            }
            printf("  %s against Metal: %zu levels, %zu texels, %zu differ, "
                   "worst channel difference %d\n",
                   name(f), levels, texels, differing, worst);
            if (worst > worst_of_all) worst_of_all = worst;
        }
        printf("  worst channel difference of all: %d\n", worst_of_all);
        return 0;
    }
}

// The place of block (x, y) in an nx-by-ny level, said the long way round and
// not as the decoder says it: the grid is a row or a column of squares, each
// in Morton order with the row's bits lowest, one square after another.
size_t place(int nx, int ny, int x, int y) {
    const int side = nx < ny ? nx : ny;
    const int square = nx < ny ? y / side : x / side;
    x %= side;
    y %= side;
    size_t at = 0;
    for (int bit = 0; (1 << bit) < side; ++bit) {
        at |= size_t((y >> bit) & 1) << (2 * bit);
        at |= size_t((x >> bit) & 1) << (2 * bit + 1);
    }
    return size_t(square) * side * side + at;
}

// A w-by-h level against the square one that repeats its blocks: the
// interpolation wraps, so the square's top left corner is the same picture.
bool cornerOfSquare(uint32_t f, int w, int h) {
    const int bw = (f & 1) ? 8 : 4;
    const int nx = w / bw, ny = h / 4;
    const int side = w > h ? w : h;
    const int sx = side / bw, sy = side / 4;
    const std::vector<uint8_t> small = noise(ios32::pvrtcLevelBytes(f, w, h), f * 977 + w * 31 + h);
    std::vector<uint8_t> big(ios32::pvrtcLevelBytes(f, side, side));
    for (int y = 0; y < sy; ++y)
        for (int x = 0; x < sx; ++x)
            memcpy(&big[place(sx, sy, x, y) * 8], &small[place(nx, ny, x % nx, y % ny) * 8], 8);
    std::vector<uint8_t> a, b;
    if (!ios32::decodePvrtc(f, w, h, small.data(), small.size(), &a) ||
        !ios32::decodePvrtc(f, side, side, big.data(), big.size(), &b))
        return false;
    for (int y = 0; y < h; ++y)
        if (memcmp(&a[size_t(y) * w * 4], &b[size_t(y) * side * 4], size_t(w) * 4) != 0)
            return false;
    return true;
}

int shapes() {
    static const int sizes[][2] = {{16, 8}, {8, 16}, {64, 16}, {16, 64}, {32, 8}, {128, 32},
                                   {32, 128}, {256, 16}, {64, 32}, {32, 64}};
    for (uint32_t f = 0x8C00; f <= 0x8C03; ++f) {
        int same = 0, asked = 0;
        for (const auto& s : sizes) {
            ++asked;
            if (cornerOfSquare(f, s[0], s[1])) ++same;
            else printf("    %s %dx%d is not the corner of its square\n", name(f), s[0], s[1]);
        }
        printf("  %s: %d of %d oblong levels are the corner of the square that repeats them\n",
               name(f), same, asked);
    }
    // One white block in a black 64x16 level, 4bpp: sixteen blocks by four.
    // Colour A opaque white, colour B the same, so the modulation says nothing.
    {
        std::vector<uint8_t> bytes(ios32::pvrtcLevelBytes(0x8C00, 64, 16), 0);
        const uint32_t black = 0x80008000u, white = 0xFFFFFFFEu;
        for (size_t i = 0; i < bytes.size() / 8; ++i) memcpy(&bytes[i * 8 + 4], &black, 4);
        memcpy(&bytes[place(16, 4, 0, 0) * 8 + 4], &white, 4);
        std::vector<uint8_t> px;
        const bool ok = ios32::decodePvrtc(0x8C00, 64, 16, bytes.data(), bytes.size(), &px);
        auto at = [&](int x, int y) { return ok ? int(px[(size_t(y) * 64 + x) * 4]) : -1; };
        printf("  a white block at the corner of a black 64x16: its centre %d, "
               "across the right edge %d, across the bottom %d, across both %d, far away %d\n",
               at(2, 2), at(63, 2), at(2, 15), at(63, 15), at(32, 8));
        // The same block one place along the long side, past the bits the
        // short side has: block 4 of the first row.
        memcpy(&bytes[place(16, 4, 0, 0) * 8 + 4], &black, 4);
        memcpy(&bytes[16 * 8 + 4], &white, 4);
        ios32::decodePvrtc(0x8C00, 64, 16, bytes.data(), bytes.size(), &px);
        int bx = -1, by = -1;
        for (int y = 0; y < 16; ++y)
            for (int x = 0; x < 64; ++x)
                if (px[(size_t(y) * 64 + x) * 4] == 255) { bx = x; by = y; }
        printf("  the seventeenth block of a 64x16 level is white at %d,%d\n", bx, by);
    }
    {
        std::vector<uint8_t> px(3, 7);
        const std::vector<uint8_t> bytes = noise(64, 5);
        printf("  a side of 24: %s; data cut short: %s; another format: %s\n",
               ios32::decodePvrtc(0x8C00, 24, 8, bytes.data(), bytes.size(), &px) ? "taken"
                                                                                  : "refused",
               ios32::decodePvrtc(0x8C00, 16, 8, bytes.data(), 56, &px) ? "taken" : "refused",
               ios32::decodePvrtc(0x8C04, 8, 8, bytes.data(), bytes.size(), &px) ? "taken"
                                                                                 : "refused");
        printf("  level bytes: 64x16 at 4bpp %zu, 4x1 at 4bpp %zu, 64x16 at 2bpp %zu, "
               "8x2 at 2bpp %zu\n",
               ios32::pvrtcLevelBytes(0x8C00, 64, 16), ios32::pvrtcLevelBytes(0x8C02, 4, 1),
               ios32::pvrtcLevelBytes(0x8C01, 64, 16), ios32::pvrtcLevelBytes(0x8C03, 8, 2));
    }
    return 0;
}

// ---- the decoder against its record
//
// The cases the two decoders were compared on: each is asked through
// ios32::decodePvrtc as an upload asks, and what is digested is everything
// the comparison read -- whether it was taken, the vector's length and its
// bytes, which for a refusal are the three it was handed.

enum class Tamper { None, Answer, Input };

struct Frozen {
    Tamper tamper = Tamper::None;
    const char* list = nullptr;  // the line whose cases are printed
    frozen::Lines lines;
    // The line being made.
    std::string name;
    uint64_t count = 0, input = frozen::kSeed, answer = frozen::kSeed;
    uint64_t cases = 0;
    size_t decoded = 0, texels = 0;

    void begin(const std::string& n) {
        name = n;
        count = 0;
        input = answer = frozen::kSeed;
    }
    void end() { lines.add(name, count, input, answer); }

    void one(const char* what, uint64_t in, uint64_t out) {
        ++count;
        input = frozen::fnvOf(input, in);
        answer = frozen::fnvOf(answer, out);
        if (list && name == list)
            printf("%s %s: asked %016llx, answered %016llx\n", name.c_str(), what, (unsigned long long)in,
                   (unsigned long long)out);
    }

    // One level. `data` may be null with a length, which is a refusal.
    void level(const char* what, uint32_t f, int32_t w, int32_t h, const uint8_t* data, size_t size) {
        std::vector<uint8_t> spoiled;
        const bool spoil = ++cases % 100 == 0;
        if (spoil && tamper == Tamper::Input && data && size) {
            spoiled.assign(data, data + size);
            spoiled[size / 2] ^= 0x10;
            data = spoiled.data();
        }
        uint64_t in = frozen::kSeed;
        in = frozen::fnvOf(in, f);
        in = frozen::fnvOf(in, w);
        in = frozen::fnvOf(in, h);
        in = frozen::fnvOf(in, uint64_t(size));
        in = frozen::fnvOf(in, uint8_t(data != nullptr));
        if (data) in = frozen::fnv(in, data, size);
        std::vector<uint8_t> px(3, 7);
        const bool ok = ios32::decodePvrtc(f, w, h, data, size, &px);
        if (ok) {
            ++decoded;
            texels += px.size() / 4;
        }
        if (spoil && tamper == Tamper::Answer && !px.empty()) px[px.size() / 2] ^= 1;
        uint64_t out = frozen::kSeed;
        out = frozen::fnvOf(out, uint8_t(ok));
        out = frozen::fnvOf(out, uint64_t(px.size()));
        out = frozen::fnv(out, px.data(), px.size());
        one(what, in, out);
    }
};

const char* shortName(uint32_t f) {
    static const char* const names[] = {"RGB4", "RGB2", "RGBA4", "RGBA2"};
    return names[f - 0x8C00];
}

void frozenRandom(Frozen& z) {
    char b[96], what[96];
    for (uint32_t f = 0x8C00; f <= 0x8C03; ++f) {
        for (int w = 1; w <= 1024; w *= 2) {
            for (int h = 1; h <= 1024; h *= 2) {
                snprintf(b, sizeof b, "pvrtc/shape/%s/%dx%d", shortName(f), w, h);
                z.begin(b);
                const size_t need = ios32::pvrtcLevelBytes(f, w, h);
                for (int seed = 0; seed < 3; ++seed) {
                    if (seed == 2 && w * h > 4096) continue;
                    const std::vector<uint8_t> bytes =
                        noise(need + (seed == 2 ? 24 : 0), (f * 2048 + w) * 2048 + h * 4 + seed);
                    snprintf(what, sizeof what, "noise %d%s", seed, seed == 2 ? " and 24 bytes to spare" : "");
                    z.level(what, f, w, h, bytes.data(), bytes.size());
                }
                z.end();
            }
        }
        static const uint8_t fills[][8] = {{0, 0, 0, 0, 0, 0, 0, 0},
                                           {255, 255, 255, 255, 255, 255, 255, 255},
                                           {0, 0, 0, 0, 1, 0, 0, 0},
                                           {1, 0, 0, 0, 1, 0, 0, 0},
                                           {1, 0, 16, 0, 1, 0, 0, 0},
                                           {0xaa, 0xaa, 0xaa, 0xaa, 0x01, 0x80, 0xff, 0x7f}};
        int nth = 0;
        for (const auto& fill : fills) {
            snprintf(b, sizeof b, "pvrtc/fill/%s/%d", shortName(f), nth++);
            z.begin(b);
            for (const auto& s : {std::pair<int, int>{64, 64}, {128, 16}, {8, 64}, {4, 4}}) {
                std::vector<uint8_t> bytes(ios32::pvrtcLevelBytes(f, s.first, s.second));
                for (size_t i = 0; i < bytes.size(); ++i) bytes[i] = fill[i % 8];
                snprintf(what, sizeof what, "%dx%d", s.first, s.second);
                z.level(what, f, s.first, s.second, bytes.data(), bytes.size());
            }
            z.end();
        }
    }
    // What is refused, and what a refusal leaves in the caller's vector.
    {
        static const int sides[] = {-8, -1, 0, 3, 5, 6, 12, 24, 100, 1 << 30, 0x7fffffff};
        const std::vector<uint8_t> bytes = noise(4096, 99);
        for (uint32_t f = 0x8BFE; f <= 0x8C05; ++f) {
            const bool known = f >= 0x8C00 && f <= 0x8C03;
            snprintf(b, sizeof b, "pvrtc/refused/%04x", f);
            z.begin(b);
            for (int bad : sides) {
                for (int good : {8, 32}) {
                    snprintf(what, sizeof what, "%dx%d", bad, good);
                    z.level(what, f, bad, good, bytes.data(), bytes.size());
                    snprintf(what, sizeof what, "%dx%d", good, bad);
                    z.level(what, f, good, bad, bytes.data(), bytes.size());
                }
            }
            for (int side : {1, 4, 8, 16, 64}) {
                const size_t need = ios32::pvrtcLevelBytes(known ? f : 0x8C00, side, side);
                snprintf(what, sizeof what, "%dx%d whole", side, side);
                z.level(what, f, side, side, bytes.data(), need);
                snprintf(what, sizeof what, "%dx%d a byte short", side, side);
                z.level(what, f, side, side, bytes.data(), need - 1);
                snprintf(what, sizeof what, "%dx%d of nothing", side, side);
                z.level(what, f, side, side, nullptr, need);
            }
            z.end();
        }
    }
    // The Rust function alone, on what the header does not let through to
    // it: a null pointer either side, and room one byte short. Each is
    // refused with nothing written.
    {
        const std::vector<uint8_t> bytes = noise(4096, 99);
        std::vector<uint8_t> out(8 * 8 * 4, 7);
        z.begin("pvrtc/abi");
        auto one = [&](const char* w, const uint8_t* data, uint8_t* to, size_t room) {
            const uint64_t in = frozen::fnvText(frozen::kSeed, w);
            uint8_t took = ios32_pvrtc_decode(0x8C00, 8, 8, data, 32, to, room);
            if (z.tamper == Tamper::Answer) took ^= 1;
            z.one(w, in, frozen::fnv(frozen::fnvOf(frozen::kSeed, took), out.data(), out.size()));
        };
        one("no data", nullptr, out.data(), out.size());
        one("nowhere to write", bytes.data(), nullptr, out.size());
        one("room a byte short", bytes.data(), out.data(), out.size() - 1);
        z.end();
    }
    for (uint32_t f = 0x8BFE; f <= 0x8C05; ++f) {
        snprintf(b, sizeof b, "pvrtc/bytes/%04x", f);
        z.begin(b);
        auto one = [&](int w, int h) {
            const uint64_t in = frozen::fnvOf(frozen::fnvOf(frozen::fnvOf(frozen::kSeed, f), w), h);
            uint64_t n = ios32::pvrtcLevelBytes(f, w, h);
            if (z.tamper == Tamper::Answer && ++z.cases % 100 == 0) ++n;
            snprintf(what, sizeof what, "%dx%d is %llu bytes", w, h, (unsigned long long)n);
            z.one(what, in, frozen::fnvOf(frozen::kSeed, n));
        };
        for (int w = -2; w <= 70; ++w)
            for (int h = -2; h <= 70; ++h) one(w, h);
        for (int big : {1 << 12, 1 << 15, 1 << 16, 1 << 30, 0x7fffffff}) {
            one(big, big);
            one(big, 1);
            one(1, big);
        }
        z.end();
    }
}

// Levels from stdin, one decoder: a line that says how many there were and
// holds a digest of what each was and a digest of each one's answer, in
// order, for whoever keeps a line a stream.
int frozenStdin(Frozen& z) {
    size_t index = 0;
    std::vector<uint8_t> bytes;
    z.begin("pvrtc/stdin");
    for (;; ++index) {
        uint8_t head[16];
        const size_t got = fread(head, 1, sizeof head, stdin);
        if (got == 0) break;
        uint32_t word[4];
        memcpy(word, head, sizeof word);
        if (got != sizeof head || word[3] > (1u << 30)) {
            printf("level %zu: the stream is cut short or is not levels\n", index);
            return 2;
        }
        bytes.resize(word[3]);
        if (word[3] && fread(bytes.data(), 1, word[3], stdin) != word[3]) {
            printf("level %zu: the stream is cut short\n", index);
            return 2;
        }
        z.level("level", word[0], int32_t(word[1]), int32_t(word[2]), bytes.data(), bytes.size());
    }
    printf("levels %zu, decoded %zu, refused %zu, texels %zu, asked %016llx, answered %016llx\n", index, z.decoded,
           index - z.decoded, z.texels, (unsigned long long)z.input, (unsigned long long)z.answer);
    return 0;
}

int frozenMode(int argc, char** argv) {
    Frozen z;
    if (argc >= 2 && !strcmp(argv[0], "--tamper")) {
        if (!strcmp(argv[1], "answer")) z.tamper = Tamper::Answer;
        else if (!strcmp(argv[1], "input")) z.tamper = Tamper::Input;
        else return 64;
        argc -= 2;
        argv += 2;
    }
    if (argc == 1 && !strcmp(argv[0], "-")) return frozenStdin(z);
    const frozen::Ask ask = frozen::ask(argc, argv);
    if (!ask.given) return 64;
    z.list = ask.list;
    frozenRandom(z);
    if (ask.list) {
        for (const auto& l : z.lines.lines)
            if (l.name == ask.list) return 0;
        fprintf(stderr, "pvrtc_check: no line %s\n", ask.list);
        return 2;
    }
    return frozen::finish(ask, "pvrtc/", z.lines);
}

}  // namespace

int main(int argc, char** argv) {
    if (argc == 2 && !strcmp(argv[1], "metal")) return againstMetal();
    if (argc == 2 && !strcmp(argv[1], "shapes")) return shapes();
    if (argc >= 3 && !strcmp(argv[1], "frozen")) {
        const int r = frozenMode(argc - 2, argv + 2);
        if (r != 64) return r;
    }
    fprintf(stderr, "usage: pvrtc_check metal | shapes |\n"
                    "       pvrtc_check frozen [--tamper answer|input] record | list NAME | FILE | -\n");
    return 64;
}
