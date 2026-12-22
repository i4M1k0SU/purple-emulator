// PVRTC1 decoded to RGBA8 on this side.
//
// Metal makes a PVRTC texture only square and a power of two on a side, and
// the iPhone OS driver made one of any power-of-two shape: a guest's 64x16
// strip is a valid texture that Metal cannot be handed. Such a texture is
// decoded here and uploaded as RGBA8. No Metal and no UIKit, so that the
// macOS tools can compare it with what a GPU makes of the same bytes.
//
// The decoder is Rust, rust/crates/ios32-pvrtc, reached through the two
// functions of ios32/rust/pvrtc.h: this header is the checks an upload's
// arguments get before anything is allocated, the room, and the call. What
// the decoder answers is on record, tests/frozen/pvrtc.txt, from when the
// C++ it was written from stood here beside it and the two were held to
// each other byte for byte; `pvrtc_check frozen` holds it to that.
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

#include "ios32/rust/pvrtc.h"

namespace ios32 {

// The bytes one mip level of a PVRTC1 texture occupies, as
// IMG_texture_compression_pvrtc gives them: never fewer than two blocks each
// way, 8x8 texels at 4bpp and 16x8 at 2bpp. Zero for a format that is not one
// of the four (0x8C00..0x8C03) or a size that is not positive.
size_t pvrtcLevelBytes(uint32_t internalformat, int32_t width, int32_t height);

// Decodes one mip level to RGBA8, tightly packed, top row first as the data
// has it. `internalformat` is one of GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG
// (0x8C00), RGB 2BPP (0x8C01), RGBA 4BPP (0x8C02) and RGBA 2BPP (0x8C03); the
// RGB formats come out with an alpha of 255 whatever the blocks say. False,
// with `rgba` untouched, for another format, a side that is not a power of
// two, or data shorter than pvrtcLevelBytes.
bool decodePvrtc(uint32_t internalformat, int32_t width, int32_t height,
                 const uint8_t* data, size_t size, std::vector<uint8_t>* rgba);

}  // namespace ios32

// The definitions, inline: header-only so that the launcher's build, which
// lists its sources one by one, needs no new file to have it.

namespace ios32 {
namespace pvrtc_detail {

inline bool pvrtcPowerOfTwo(int32_t v) { return v > 0 && (v & (v - 1)) == 0; }

}  // namespace pvrtc_detail

inline size_t pvrtcLevelBytes(uint32_t internalformat, int32_t width, int32_t height) {
    return ios32_pvrtc_level_bytes(internalformat, width, height);
}

inline bool decodePvrtc(uint32_t internalformat, int32_t width, int32_t height,
                 const uint8_t* data, size_t size, std::vector<uint8_t>* rgba) {
    // Checked here, and before anything is allocated: a level's bytes bound
    // its texels, so a size the data cannot back is refused without asking
    // for the room it would take.
    if (internalformat < 0x8C00 || internalformat > 0x8C03 || !data || !rgba ||
        !pvrtc_detail::pvrtcPowerOfTwo(width) || !pvrtc_detail::pvrtcPowerOfTwo(height))
        return false;
    if (size < ios32_pvrtc_level_bytes(internalformat, width, height)) return false;
    std::vector<uint8_t> out(size_t(width) * height * 4);
    if (!ios32_pvrtc_decode(internalformat, width, height, data, size, out.data(), out.size()))
        return false;
    rgba->swap(out);
    return true;
}

}  // namespace ios32
