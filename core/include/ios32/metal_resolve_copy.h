// The draw a multisample resolve is made with when a blit cannot make it.
//
// A blit copies bytes, so it wants the two textures in one format and leaves
// row 0 where row 0 was. A resolve is between two framebuffers, and those can
// differ in both: the multisampled renderbuffer is made like the drawable
// (BGRA8, rows from the top) and an engine may resolve it into a texture of
// its own (RGBA8, rows in GL's order). The copy is then one triangle over the
// whole destination whose fragment reads the texel it stands on -- the format
// is converted by the read and the write, as any draw's is -- or the texel the
// same distance from the other edge when the row orders differ.
//
// Only the shader, as text, with the names of its functions: no Metal here,
// so that metal_gl.mm and the macOS tool that asks a GPU what it does
// (tools/resolve_copy_check.mm) are handed the same source.
#pragma once

namespace ios32 {

inline constexpr char kResolveCopyMsl[] = R"MSL(
#include <metal_stdlib>
using namespace metal;
struct ios32_resolve_copy_out { float4 pos [[position]]; };
// One oversized triangle from the vertex id alone, as the quad clear's is.
vertex ios32_resolve_copy_out ios32_resolve_copy_vs(uint vid [[vertex_id]]) {
    ios32_resolve_copy_out o;
    o.pos = float4(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0, 0.0, 1.0);
    return o;
}
// The fragment's position is its pixel's centre, so the truncation is the
// pixel: no sampler, no filter, and no coordinate to round.
fragment float4 ios32_resolve_copy_fs(ios32_resolve_copy_out in [[stage_in]],
                                      texture2d<float, access::read> src [[texture(0)]]) {
    return src.read(uint2(in.pos.xy));
}
fragment float4 ios32_resolve_copy_flip_fs(ios32_resolve_copy_out in [[stage_in]],
                                           texture2d<float, access::read> src [[texture(0)]]) {
    const uint2 at = uint2(in.pos.xy);
    return src.read(uint2(at.x, src.get_height() - 1u - at.y));
}
)MSL";

inline constexpr char kResolveCopyVertex[] = "ios32_resolve_copy_vs";
inline constexpr char kResolveCopyFragment[] = "ios32_resolve_copy_fs";
inline constexpr char kResolveCopyFlipFragment[] = "ios32_resolve_copy_flip_fs";

}  // namespace ios32
