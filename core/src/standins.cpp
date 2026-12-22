// See ios32/standins.h. What is left here is the one stand-in that hands the
// guest a block of its own heap, which is the bridge's and C++: stb_image's
// inflate. The cascade and the row resample, and the process's state of the
// stand-ins, are Rust (rust/crates/ios32-interpreter/src/standin.rs).

#include "ios32/standins.h"

#include <zlib.h>

#include <cstdio>
#include <cstring>
#include <vector>

#include "ios32/cpu.h"
#include "ios32/guest_memory.h"
#include "ios32/libc_bridge.h"
#include "ios32/rust/interpreter.h"

namespace ios32 {

namespace {

// stb_image's own guess, and the reason the argument exists: the caller hands
// in a size it thinks the output will be, and stb grows from there. This side
// does not have to guess -- inflate says when it needs more room -- but the
// growth still has to stop somewhere. Where stb stops is where realloc fails,
// and the guest heap is 768 MB now, so the line is drawn well past any picture
// an app of this era carries and the heap itself says no below it. It was 12
// MB, a quarter of the 48 MB heap there used to be, and that declined a
// 2048-pixel texture atlas -- 1.8 MB of PNG, 16 MB of pixels -- which
// stb would have decoded: the guest was handed no image and faulted on it.
constexpr uint32_t kMaxInflate = 128u * 1024 * 1024;

// The stream, inflated into a host buffer first.
//
// Into a host vector and not straight into the guest's heap, because the size
// is not known until it is done and a guest block cannot be grown without
// moving it -- which would hand the caller a pointer whose block it did not
// get. One copy at the end is cheaper than being wrong about that, and it is
// a memcpy against an inflate.
bool inflateAll(const uint8_t* in, size_t n, std::vector<uint8_t>& out,
                const char** why) {
    // The zlib header is read here and the rest inflated raw, rather than
    // handing the whole stream to zlib with windowBits 15 and letting it do
    // both. The difference is the trailing adler32: zlib checks it and fails
    // the stream when it does not match, and stb_image never looks at it --
    // parse_zlib_header reads the two bytes, checks cm and the %31, refuses a
    // preset dictionary, and nothing afterwards touches the checksum.
    //
    // So a PNG whose adler32 is wrong is one the guest's own stb has been
    // decoding all along. Replacing stb with something stricter would turn a
    // picture that worked into a picture that does not, which is the one
    // outcome a stand-in must never produce -- it is supposed to be the same
    // function, faster, not a better one.
    if (n < 2) {
        *why = "shorter than a zlib header";
        return false;
    }
    const unsigned cmf = in[0], flg = in[1];
    if ((cmf * 256 + flg) % 31 != 0) {
        *why = "bad zlib header";
        return false;
    }
    if (flg & 32) {
        *why = "preset dictionary";  // stb refuses these too
        return false;
    }
    if ((cmf & 15) != 8) {
        *why = "not deflate";
        return false;
    }
    z_stream z{};
    // Negative windowBits: the header is already past and the checksum after
    // it is not this side's business, exactly as above.
    if (inflateInit2(&z, -15) != Z_OK) {
        *why = "inflateInit2";
        return false;
    }
    z.next_in = const_cast<Bytef*>(in + 2);
    z.avail_in = static_cast<uInt>(n - 2);
    out.resize(n * 4 < 4096 ? 4096 : n * 4);
    size_t have = 0;
    for (;;) {
        if (have == out.size()) {
            if (out.size() >= kMaxInflate) {
                inflateEnd(&z);
                *why = "output past the cap";
                return false;
            }
            size_t want = out.size() * 2;
            out.resize(want > kMaxInflate ? kMaxInflate : want);
        }
        z.next_out = out.data() + have;
        z.avail_out = static_cast<uInt>(out.size() - have);
        const int r = inflate(&z, Z_NO_FLUSH);
        have = out.size() - z.avail_out;
        if (r == Z_STREAM_END) break;
        if (r == Z_OK || r == Z_BUF_ERROR) {
            // Z_BUF_ERROR with room left and nothing consumed is a truncated
            // stream, not a reason to loop forever.
            if (r == Z_BUF_ERROR && z.avail_out != 0) {
                inflateEnd(&z);
                *why = "truncated";
                return false;
            }
            continue;
        }
        inflateEnd(&z);
        *why = z.msg ? z.msg : "inflate";
        return false;
    }
    inflateEnd(&z);
    out.resize(have);
    return true;
}

}  // namespace

// char* stbi_zlib_decode_malloc_guesssize(const char* buf, int len,
//                                         int initial_size, int* outlen)
//
// The disassembly of a guest's copy, which is what this was written
// against: r0 -> r4 (buffer), r1 -> r6 (len), r2 -> r5 (initial_size, handed
// straight to malloc), r3 -> r8 (outlen). It builds a zbuf on the stack whose
// zbuffer and zbuffer_end are buffer and buffer+len, calls do_zlib with
// expandable=1 and parse_header=1, and on success returns a.zout_start after
// writing a.zout - a.zout_start through outlen. On failure it frees
// a.zout_start and returns zero.
//
// initial_size is not used here beyond being ignored on purpose: it is stb's
// hint about how much to malloc before it knows, and this side knows.
void stbiZlibDecodeStandin(CpuState& cpu, GuestMemory& memory, GuestHeap& heap) {
    const uint32_t buf = cpu.r[0];
    const int32_t len = static_cast<int32_t>(cpu.r[1]);
    const uint32_t outlen = cpu.r[3];

    auto fail = [&](const char* why) {
        static int said = 0;
        if (said < 8) {
            ++said;
            fprintf(stderr,
                    "ios32: standin: stbi_zlib_decode(%#x, %d) declined: %s; "
                    "the guest's own copy is not run, so it answers null "
                    "exactly as it would have on a stream it could not read\n",
                    buf, len, why);
        }
        cpu.r[0] = 0;
        ios32_standin_counted(static_cast<uint32_t>(StandinId::StbiZlibDecodeMallocGuesssize), 0);
    };

    if (len <= 0) return fail("length is not positive");
    // The whole input has to be inside one region the guest may read, because
    // this reads it directly rather than a word at a time through the memory
    // object that would have checked.
    const uint64_t end = static_cast<uint64_t>(buf) + static_cast<uint32_t>(len);
    if (!buf || memory.regionEnd(buf) < end) return fail("input is not mapped");

    std::vector<uint8_t> out;
    const char* why = "";
    if (!inflateAll(memory.host(buf), static_cast<size_t>(len), out, &why))
        return fail(why);

    // From the guest's own heap, because the caller frees it with the guest's
    // own free.
    //
    // At least initial_size, because that is what stb would have handed back:
    // it mallocs the guess first and only ever grows it, so a caller that
    // relies on the block being no smaller than what it asked for is relying
    // on something that has always been true. Capped, since initial_size is
    // the guest's word. An empty stream is legal and gets
    // one byte rather than zero, so the caller has a pointer it can free
    // either way.
    const uint32_t n = static_cast<uint32_t>(out.size());
    const uint32_t guess = cpu.r[2] <= kMaxInflate ? cpu.r[2] : 0;
    const uint32_t want = n > guess ? n : guess;
    const uint32_t p = heap.alloc(want ? want : 1);
    if (!p) return fail("the guest heap is full");
    if (n) memory.writeBytes(p, out.data(), n);
    if (outlen && memory.regionEnd(outlen) >= static_cast<uint64_t>(outlen) + 4)
        memory.write<uint32_t>(outlen, n);

    cpu.r[0] = p;
    ios32_standin_counted(static_cast<uint32_t>(StandinId::StbiZlibDecodeMallocGuesssize), n);
}

bool standinInflate(const uint8_t* in, size_t n, std::vector<uint8_t>& out,
                  const char** why) {
    return inflateAll(in, n, out, why);
}

}  // namespace ios32
