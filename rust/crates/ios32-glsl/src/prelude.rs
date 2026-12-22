//! What every translation begins with: MSL's library, and the helpers for what GLSL has and MSL has not.
//!
//! The raw string that was `kPrelude` of `core/src/glsl_msl.cpp`, byte for byte but for the words
//! of two of its comments. Every program's MSL begins with it, so any byte changed here, a
//! comment's too, changes the MSL of every program that translates: each answer line of
//! tests/frozen/glsl.txt and each `ok msl=` of tests/shaders/edge/expected.tsv is made again with
//! it, and nothing else about an answer moves. So nothing here is reflowed or reworded for its own sake.
//! The renderer keeps the Metal libraries it compiled by the whole MSL, in the process
//! (`compileProgram`, core/src/metal_gl/programs_clear_textures.mm), so a prelude changed is a
//! source never compiled before and no library made of the old one can be found for it.

/// The one place the two languages disagree on maths rather than spelling: GLSL's mod() floors, C's
/// fmod() truncates, and they differ for negative operands -- which is exactly where a wrapping texture
/// coordinate lives.
pub(crate) const PRELUDE: &[u8] = br##"#include <metal_stdlib>
using namespace metal;

template <typename T> inline T ios32_mod(T x, T y) { return x - y * floor(x / y); }
template <typename T, int N> inline vec<T, N> ios32_mod(vec<T, N> x, T y) { return x - y * floor(x / y); }
#define IOS32_NARROW(NAME, R, E) \
    constexpr inline R##2 NAME##2(float x) { return R##2(E(x)); } \
    constexpr inline R##2 NAME##2(int x) { return R##2(E(x)); } \
    constexpr inline R##2 NAME##2(bool x) { return R##2(E(x)); } \
    template <typename T, int N> constexpr inline R##2 NAME##2(vec<T, N> v) { return R##2(E(v.x), E(v.y)); } \
    constexpr inline R##3 NAME##3(float x) { return R##3(E(x)); } \
    constexpr inline R##3 NAME##3(int x) { return R##3(E(x)); } \
    constexpr inline R##3 NAME##3(bool x) { return R##3(E(x)); } \
    template <typename T, int N> constexpr inline R##3 NAME##3(vec<T, N> v) { return R##3(E(v.x), E(v.y), E(v.z)); }
IOS32_NARROW(ios32_vec, float, float)
IOS32_NARROW(ios32_ivec, int, int)
IOS32_NARROW(ios32_bvec, bool, bool)
#undef IOS32_NARROW
// constexpr, all of them: a global `const vec4 k = vec4(vec3(c_zero), c_one);`
// is translated to a call of these, and a call the compiler cannot fold makes
// the constant a global constructor -- which Metal compiles and then refuses
// when the library is linked ("cannot have global constructors").
template <typename T> constexpr inline void ios32_put(thread float* c, thread int& k, int m, T x) {
    if (k < m) c[k++] = float(x);
}
template <typename T, int N> constexpr inline void ios32_put(thread float* c, thread int& k, int m, vec<T, N> v) {
    for (int i = 0; i < N; ++i) if (k < m) c[k++] = float(v[i]);
}
template <typename A, typename B> constexpr inline float2 ios32_vec2(A a, B b) {
    float c[2] = {0, 0}; int k = 0; ios32_put(c, k, 2, a); ios32_put(c, k, 2, b);
    return float2(c[0], c[1]);
}
template <typename A, typename B> constexpr inline float3 ios32_vec3(A a, B b) {
    float c[3] = {0, 0, 0}; int k = 0; ios32_put(c, k, 3, a); ios32_put(c, k, 3, b);
    return float3(c[0], c[1], c[2]);
}
template <typename A, typename B, typename C> constexpr inline float3 ios32_vec3(A a, B b, C d) {
    float c[3] = {0, 0, 0}; int k = 0; ios32_put(c, k, 3, a); ios32_put(c, k, 3, b);
    ios32_put(c, k, 3, d); return float3(c[0], c[1], c[2]);
}
template <typename A, typename B> constexpr inline float4 ios32_vec4(A a, B b) {
    float c[4] = {0, 0, 0, 0}; int k = 0; ios32_put(c, k, 4, a); ios32_put(c, k, 4, b);
    return float4(c[0], c[1], c[2], c[3]);
}
template <typename A, typename B, typename C> constexpr inline float4 ios32_vec4(A a, B b, C d) {
    float c[4] = {0, 0, 0, 0}; int k = 0; ios32_put(c, k, 4, a); ios32_put(c, k, 4, b);
    ios32_put(c, k, 4, d); return float4(c[0], c[1], c[2], c[3]);
}
template <typename A, typename B, typename C, typename D> constexpr inline float4 ios32_vec4(A a, B b, C d, D e) {
    float c[4] = {0, 0, 0, 0}; int k = 0; ios32_put(c, k, 4, a); ios32_put(c, k, 4, b);
    ios32_put(c, k, 4, d); ios32_put(c, k, 4, e); return float4(c[0], c[1], c[2], c[3]);
}
template <typename T> inline T ios32_radians(T d) { return d * 0.017453292519943295f; }
template <typename T> inline T ios32_degrees(T r) { return r * 57.29577951308232f; }
inline float2x2 ios32_matrixCompMult(float2x2 a, float2x2 b) {
    return float2x2(a[0] * b[0], a[1] * b[1]);
}
inline float3x3 ios32_matrixCompMult(float3x3 a, float3x3 b) {
    return float3x3(a[0] * b[0], a[1] * b[1], a[2] * b[2]);
}
inline float4x4 ios32_matrixCompMult(float4x4 a, float4x4 b) {
    return float4x4(a[0] * b[0], a[1] * b[1], a[2] * b[2], a[3] * b[3]);
}
// A matrix made of one value. GLSL takes a scalar as the diagonal and another
// matrix as its upper-left corner, with the identity's elements wherever the
// source has none; MSL constructs a matrix from a scalar or from columns and
// from nothing else. A vertex shader often makes its normal matrix as
// mat3(modelView), of a mat4, and every program that did failed to build.
inline float2x2 ios32_mat2(float s) { return float2x2(float2(s, 0), float2(0, s)); }
inline float2x2 ios32_mat2(float4 v) { return float2x2(v.xy, v.zw); }
inline float2x2 ios32_mat2(float2x2 m) { return m; }
inline float2x2 ios32_mat2(float3x3 m) { return float2x2(m[0].xy, m[1].xy); }
inline float2x2 ios32_mat2(float4x4 m) { return float2x2(m[0].xy, m[1].xy); }
inline float3x3 ios32_mat3(float s) {
    return float3x3(float3(s, 0, 0), float3(0, s, 0), float3(0, 0, s));
}
inline float3x3 ios32_mat3(float2x2 m) {
    return float3x3(float3(m[0], 0), float3(m[1], 0), float3(0, 0, 1));
}
inline float3x3 ios32_mat3(float3x3 m) { return m; }
inline float3x3 ios32_mat3(float4x4 m) { return float3x3(m[0].xyz, m[1].xyz, m[2].xyz); }
inline float4x4 ios32_mat4(float s) {
    return float4x4(float4(s, 0, 0, 0), float4(0, s, 0, 0), float4(0, 0, s, 0),
                    float4(0, 0, 0, s));
}
inline float4x4 ios32_mat4(float2x2 m) {
    return float4x4(float4(m[0], 0, 0), float4(m[1], 0, 0), float4(0, 0, 1, 0),
                    float4(0, 0, 0, 1));
}
inline float4x4 ios32_mat4(float3x3 m) {
    return float4x4(float4(m[0], 0), float4(m[1], 0), float4(m[2], 0), float4(0, 0, 0, 1));
}
inline float4x4 ios32_mat4(float4x4 m) { return m; }
// A matrix made of several values. GLSL fills a matrix from the components of
// its arguments in the order they come, column by column, whatever mix of
// vectors and scalars carries them: `mat4(a, b, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0,
// 0.0, 1.0)` with a and b a vec4 each is two columns and then eight numbers.
// MSL takes the columns, or every element as a scalar, and nothing between
// ("no matching constructor for initialization of 'metal::float4x4'"), so
// every program with such a shader in it failed to link. The components are
// laid end to end, as for a vector above, and the columns cut from that.
// constexpr for the same reason as there.
template <typename... A> constexpr inline float2x2 ios32_mat2n(A... a) {
    float c[4] = {0, 0, 0, 0}; int k = 0;
    int each[] = {(ios32_put(c, k, 4, a), 0)...}; (void)each;
    return float2x2(float2(c[0], c[1]), float2(c[2], c[3]));
}
template <typename... A> constexpr inline float3x3 ios32_mat3n(A... a) {
    float c[9] = {0, 0, 0, 0, 0, 0, 0, 0, 0}; int k = 0;
    int each[] = {(ios32_put(c, k, 9, a), 0)...}; (void)each;
    return float3x3(float3(c[0], c[1], c[2]), float3(c[3], c[4], c[5]),
                    float3(c[6], c[7], c[8]));
}
template <typename... A> constexpr inline float4x4 ios32_mat4n(A... a) {
    float c[16] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}; int k = 0;
    int each[] = {(ios32_put(c, k, 16, a), 0)...}; (void)each;
    return float4x4(float4(c[0], c[1], c[2], c[3]), float4(c[4], c[5], c[6], c[7]),
                    float4(c[8], c[9], c[10], c[11]), float4(c[12], c[13], c[14], c[15]));
}
template <typename T> inline auto ios32_lessThan(T a, T b) { return a < b; }
template <typename T> inline auto ios32_lessThanEqual(T a, T b) { return a <= b; }
template <typename T> inline auto ios32_greaterThan(T a, T b) { return a > b; }
template <typename T> inline auto ios32_greaterThanEqual(T a, T b) { return a >= b; }
template <typename T> inline auto ios32_equal(T a, T b) { return a == b; }
template <typename T> inline auto ios32_notEqual(T a, T b) { return a != b; }
template <typename T> inline T ios32_not(T a) { return !a; }

// GLSL's == and != compare whole values -- every component of a vector or a
// matrix -- and answer one bool. MSL's compare component by component and
// answer a vector, which an `if` will not take: a fragment shader that tests
// a colour against a key colour, an `==` of two vec3s, failed to build, and
// so did its program. Scalars keep the plain comparison, whatever mix of
// types the shader wrote, because the template takes them as they come.
template <typename A, typename B> inline bool ios32_eq(A a, B b) { return a == b; }
inline bool ios32_eq(float2 a, float2 b) { return all(a == b); }
inline bool ios32_eq(float3 a, float3 b) { return all(a == b); }
inline bool ios32_eq(float4 a, float4 b) { return all(a == b); }
inline bool ios32_eq(int2 a, int2 b) { return all(a == b); }
inline bool ios32_eq(int3 a, int3 b) { return all(a == b); }
inline bool ios32_eq(int4 a, int4 b) { return all(a == b); }
inline bool ios32_eq(bool2 a, bool2 b) { return all(a == b); }
inline bool ios32_eq(bool3 a, bool3 b) { return all(a == b); }
inline bool ios32_eq(bool4 a, bool4 b) { return all(a == b); }
inline bool ios32_eq(float2x2 a, float2x2 b) { return all(a[0] == b[0]) && all(a[1] == b[1]); }
inline bool ios32_eq(float3x3 a, float3x3 b) {
    return all(a[0] == b[0]) && all(a[1] == b[1]) && all(a[2] == b[2]);
}
inline bool ios32_eq(float4x4 a, float4x4 b) {
    return all(a[0] == b[0]) && all(a[1] == b[1]) && all(a[2] == b[2]) && all(a[3] == b[3]);
}

// texture2DProj divides through by the last component of its coordinate, and
// which component that is depends on whether the argument is a vec3 or a vec4 --
// a distinction this translator does not track types finely enough to make, so
// overload resolution makes it instead.
inline float2 ios32_proj(float3 v) { return v.xy / v.z; }
inline float2 ios32_proj(float4 v) { return v.xy / v.w; }
inline float3 ios32_proj3(float4 v) { return v.xyz / v.w; }

// GL_EXT_shadow_samplers: the reference is the coordinate's third component
// (after the divide, for the Proj form), and the answer is 1 where it is at or
// in front of the stored depth -- TEXTURE_COMPARE_FUNC's LEQUAL, which is the
// default and the only function the era's shadow maps were written against.
// The comparison is made by a sampler of the shader's own rather than the one
// bound beside the texture: GL keeps the compare mode on the texture, and a
// sampler state that carries a comparison is one more thing every bind would
// have to get right. Linear, as a PowerVR filtered a depth texture: four
// comparisons blended, which is the soft edge the art was drawn for.
constexpr sampler ios32_shadow_smp(compare_func::less_equal, filter::linear,
                                   address::clamp_to_edge);
inline float ios32_shadow(depth2d<float> t, float3 c) {
    return t.sample_compare(ios32_shadow_smp, c.xy, c.z);
}
inline float ios32_shadow_proj(depth2d<float> t, float4 c) {
    return t.sample_compare(ios32_shadow_smp, c.xy / c.w, c.z / c.w);
}
"##;
