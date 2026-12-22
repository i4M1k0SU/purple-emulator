// The Rust core's C ABI: the PVRTC1 decoder (rust/crates/ios32-pvrtc).
//
// Not called from where a texture is uploaded: ios32/pvrtc_decode.h is what
// that includes, and it comes here for every level, having checked the
// arguments and made the room.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The bytes one mip level of a PVRTC1 texture occupies: never fewer than two
// blocks each way. Zero for a format that is not one of the four
// (0x8C00..0x8C03) or a size that is not positive.
size_t ios32_pvrtc_level_bytes(uint32_t internalformat, int32_t width, int32_t height);

// Decodes one mip level into the first width * height * 4 bytes of `rgba`:
// RGBA8, tightly packed, top row first as the data has it. False, with nothing
// written, for a null pointer, a format that is not one of the four, a side
// that is not a power of two, `size` less than the level's bytes, or
// `rgba_len` less than the level's texels take. `data` and `rgba` do not
// overlap.
bool ios32_pvrtc_decode(uint32_t internalformat, int32_t width, int32_t height,
                        const uint8_t* data, size_t size, uint8_t* rgba, size_t rgba_len);

#ifdef __cplusplus
}  // extern "C"
#endif
