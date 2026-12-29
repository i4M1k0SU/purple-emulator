// What a GLKBaseEffect draws with: the GLSL ES 2.0 program for a set of its
// properties, and the matrices that program is handed.
//
// GLKit's own effect writes its shaders for the host's OpenGL ES, and a guest
// here draws through this side's GL -- so the effect is a stand-in (see
// Ios32GLKBaseEffect in the bridge) and the program is written here. Nothing in
// this header touches GL: it is the part of the stand-in that can be checked
// without a context, by putting each variant through the shader translator.
//
// The program is the fixed-function pipeline GLKit documents for the effect: a
// colour, up to two textures combined in order, up to three lights against one
// material, and fog. One variant per combination of what is switched on, so a
// program reads nothing it was not given.
#pragma once

#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>

namespace ios32 {

// GLKVertexAttrib, which is what a guest names its arrays by: the program's
// attributes are bound to these and to nothing else.
enum GlkVertexAttrib : uint32_t {
    kGlkAttribPosition = 0,
    kGlkAttribNormal = 1,
    kGlkAttribColor = 2,
    kGlkAttribTexCoord0 = 3,
    kGlkAttribTexCoord1 = 4,
};

// What a variant has switched on.
enum GlkEffectFeature : uint32_t {
    kGlkTexture0 = 1u << 0,
    kGlkTexture1 = 1u << 1,
    // GLKTextureEnvMode of each unit, two bits apiece: replace 0, modulate 1,
    // decal 2.
    kGlkEnvShift0 = 2,
    kGlkEnvShift1 = 4,
    kGlkLight0 = 1u << 6,
    kGlkLight1 = 1u << 7,
    kGlkLight2 = 1u << 8,
    kGlkLights = kGlkLight0 | kGlkLight1 | kGlkLight2,
    // The vertex colour is the material's ambient and diffuse.
    kGlkColorMaterial = 1u << 9,
    kGlkFog = 1u << 10,
    // GLKFogMode, two bits: exp 0, exp2 1, linear 2.
    kGlkFogShift = 11,
    // GLKLightingTypePerPixel: the lights are summed in the fragment shader.
    kGlkPerPixel = 1u << 13,
    kGlkFeatureBits = 14,
};

// A feature word with the bits that change nothing taken off, so that two
// effects that draw alike share a program: a texture's mode when the texture
// is off, the lighting type and the colour material when no light is on, the
// fog's mode when there is no fog.
inline uint32_t glkEffectCanonical(uint32_t f) {
    f &= (1u << kGlkFeatureBits) - 1;
    if (!(f & kGlkTexture0)) f &= ~(3u << kGlkEnvShift0);
    if (!(f & kGlkTexture1)) f &= ~(3u << kGlkEnvShift1);
    if (!(f & kGlkLights)) f &= ~(kGlkColorMaterial | kGlkPerPixel);
    if (!(f & kGlkFog)) f &= ~(3u << kGlkFogShift);
    return f;
}

// The two shaders of a variant.
//
// Uniforms, by name, each declared only where the variant reads it:
//   u_mvp            projection * modelview
//   u_mv, u_normal   modelview and its inverse transpose, for lights and fog
//   u_tex0, u_tex1   the two units
//   u_lN_pos         light N's position in eye space, w 0 for a direction
//   u_lN_ambient, u_lN_diffuse, u_lN_specular
//   u_lN_spot        its spot direction in eye space, and the cosine of the
//                    cutoff in w -- -2 for a light that is not a spot
//   u_lN_att         constant, linear and quadratic attenuation, and the spot
//                    exponent in w
//   u_mat_ambient, u_mat_diffuse, u_mat_specular, u_mat_emissive,
//   u_mat_shininess, u_model_ambient
//   u_fog_color, u_fog_params (density, start, end)
//
// With no light on, the colour is the colour attribute: a constant colour is
// given as that attribute's constant, which is what an array that is switched
// off reads (see -prepareToDraw).
inline void glkEffectShaderSource(uint32_t features, std::string* vs, std::string* fs) {
    const uint32_t f = glkEffectCanonical(features);
    const bool tex0 = f & kGlkTexture0, tex1 = f & kGlkTexture1;
    const bool lit = f & kGlkLights;
    const bool per_pixel = lit && (f & kGlkPerPixel);
    const bool color_material = f & kGlkColorMaterial;
    const bool fog = f & kGlkFog;
    const uint32_t fog_mode = (f >> kGlkFogShift) & 3u;
    // The vertex colour is read when nothing is lit, and when it is the
    // material.
    const bool vertex_color = !lit || color_material;

    // One light's share, the same text in whichever stage sums the lights.
    // lpos.w is 0 for a direction and 1 for a place, so one expression is
    // both: the vector to the light, and an attenuation that is 1 without a
    // distance. spot.w below -1 is "not a spot", and the cone is then 1.
    const std::string light_fn =
        "vec4 ios32Light(vec3 n, vec3 p, vec4 lpos, vec4 la, vec4 ld, vec4 ls,\n"
        "                vec4 spot, vec4 att, vec4 ma, vec4 md) {\n"
        "    vec3 lv = lpos.xyz - p * lpos.w;\n"
        "    float d = length(lv);\n"
        "    vec3 l = lv / max(d, 0.000001);\n"
        "    float a = 1.0 / (att.x + lpos.w * (att.y * d + att.z * d * d));\n"
        "    float sd = max(dot(-l, spot.xyz), 0.0001);\n"
        "    float cone = step(spot.w, sd) * pow(sd, att.w);\n"
        "    a *= mix(1.0, cone, step(-1.5, spot.w));\n"
        "    float nl = max(dot(n, l), 0.0);\n"
        "    vec3 h = normalize(l + normalize(-p));\n"
        "    float sp = step(0.0001, nl) *\n"
        "               pow(max(dot(n, h), 0.0001), max(u_mat_shininess, 0.0001));\n"
        "    return a * (la * ma + nl * ld * md + sp * ls * u_mat_specular);\n"
        "}\n";
    std::string light_uniforms =
        "uniform vec4 u_mat_ambient;\n"
        "uniform vec4 u_mat_diffuse;\n"
        "uniform vec4 u_mat_specular;\n"
        "uniform vec4 u_mat_emissive;\n"
        "uniform float u_mat_shininess;\n"
        "uniform vec4 u_model_ambient;\n";
    // The sum: the material's own light, the scene's ambient, then each light
    // that is on. The alpha is the diffuse material's, as fixed-function GL
    // has it.
    std::string light_sum =
        std::string("    vec4 ma = ") + (color_material ? "COLOR" : "u_mat_ambient") + ";\n" +
        "    vec4 md = " + (color_material ? "COLOR" : "u_mat_diffuse") + ";\n" +
        "    vec4 lit = u_mat_emissive + ma * u_model_ambient;\n";
    for (int i = 0; i < 3; ++i) {
        if (!(f & (kGlkLight0 << i))) continue;
        const std::string n = "u_l" + std::to_string(i);
        light_uniforms += "uniform vec4 " + n + "_pos;\n" +
                          "uniform vec4 " + n + "_ambient;\n" +
                          "uniform vec4 " + n + "_diffuse;\n" +
                          "uniform vec4 " + n + "_specular;\n" +
                          "uniform vec4 " + n + "_spot;\n" +
                          "uniform vec4 " + n + "_att;\n";
        light_sum += "    lit += ios32Light(N, P, " + n + "_pos, " + n + "_ambient, " + n +
                     "_diffuse, " + n + "_specular, " + n + "_spot, " + n + "_att, ma, md);\n";
    }
    light_sum += "    lit.a = md.a;\n"
                 "    lit = clamp(lit, 0.0, 1.0);\n";
    auto with = [](std::string text, const std::string& what, const std::string& by) {
        for (size_t at = text.find(what); at != std::string::npos;
             at = text.find(what, at + by.size())) {
            text.replace(at, what.size(), by);
        }
        return text;
    };

    std::string v =
        "attribute vec4 a_position;\n"
        "uniform mat4 u_mvp;\n";
    if (lit) v += "attribute vec3 a_normal;\nuniform mat3 u_normal;\n";
    if (lit || fog) v += "uniform mat4 u_mv;\n";
    if (vertex_color) v += "attribute vec4 a_color;\n";
    if (tex0) v += "attribute vec2 a_texCoord0;\nvarying vec2 v_tex0;\n";
    if (tex1) v += "attribute vec2 a_texCoord1;\nvarying vec2 v_tex1;\n";
    if (!per_pixel || color_material) v += "varying vec4 v_color;\n";
    if (per_pixel) v += "varying vec3 v_normal;\nvarying vec3 v_eye;\n";
    if (fog) v += "uniform vec3 u_fog_params;\nvarying float v_fog;\n";
    if (lit && !per_pixel) v += light_uniforms + light_fn;
    v += "void main() {\n"
         "    gl_Position = u_mvp * a_position;\n";
    if (lit || fog) v += "    vec3 P = (u_mv * a_position).xyz;\n";
    if (lit) v += "    vec3 N = normalize(u_normal * a_normal);\n";
    if (lit && !per_pixel) {
        v += with(light_sum, "COLOR", "a_color") + "    v_color = lit;\n";
    } else if (per_pixel) {
        v += "    v_normal = N;\n    v_eye = P;\n";
        if (color_material) v += "    v_color = a_color;\n";
    } else {
        v += "    v_color = a_color;\n";
    }
    if (tex0) v += "    v_tex0 = a_texCoord0;\n";
    if (tex1) v += "    v_tex1 = a_texCoord1;\n";
    if (fog) {
        // How far from the eye, and what is left of the colour at that
        // distance.
        v += "    float fz = length(P);\n";
        if (fog_mode == 0) v += "    float ff = exp(-u_fog_params.x * fz);\n";
        else if (fog_mode == 1)
            v += "    float ff = exp(-(u_fog_params.x * fz) * (u_fog_params.x * fz));\n";
        else
            v += "    float ff = (u_fog_params.z - fz) /\n"
                 "               max(u_fog_params.z - u_fog_params.y, 0.000001);\n";
        v += "    v_fog = clamp(ff, 0.0, 1.0);\n";
    }
    v += "}\n";

    std::string p = "precision highp float;\n";
    if (!per_pixel || color_material) p += "varying vec4 v_color;\n";
    if (per_pixel) p += "varying vec3 v_normal;\nvarying vec3 v_eye;\n" + light_uniforms + light_fn;
    if (tex0) p += "uniform sampler2D u_tex0;\nvarying vec2 v_tex0;\n";
    if (tex1) p += "uniform sampler2D u_tex1;\nvarying vec2 v_tex1;\n";
    if (fog) p += "uniform vec4 u_fog_color;\nvarying float v_fog;\n";
    p += "void main() {\n";
    if (per_pixel) {
        p += "    vec3 N = normalize(v_normal);\n    vec3 P = v_eye;\n" +
             with(light_sum, "COLOR", "v_color") + "    vec4 c = lit;\n";
    } else {
        p += "    vec4 c = v_color;\n";
    }
    for (int i = 0; i < 2; ++i) {
        if (!(f & (kGlkTexture0 << i))) continue;
        const std::string n = std::to_string(i);
        const uint32_t mode = (f >> (i ? kGlkEnvShift1 : kGlkEnvShift0)) & 3u;
        p += "    vec4 t" + n + " = texture2D(u_tex" + n + ", v_tex" + n + ");\n";
        if (mode == 0) p += "    c = t" + n + ";\n";
        else if (mode == 2) p += "    c.rgb = mix(c.rgb, t" + n + ".rgb, t" + n + ".a);\n";
        else p += "    c *= t" + n + ";\n";
    }
    if (fog) p += "    c.rgb = mix(u_fog_color.rgb, c.rgb, v_fog);\n";
    p += "    gl_FragColor = c;\n}\n";

    if (vs) *vs = v;
    if (fs) *fs = p;
}

// a * b, both column-major as GLKMatrix4 is.
inline void glkMultiply4(const float* a, const float* b, float* out) {
    float r[16];
    for (int c = 0; c < 4; ++c) {
        for (int row = 0; row < 4; ++row) {
            r[c * 4 + row] = a[0 * 4 + row] * b[c * 4 + 0] + a[1 * 4 + row] * b[c * 4 + 1] +
                             a[2 * 4 + row] * b[c * 4 + 2] + a[3 * 4 + row] * b[c * 4 + 3];
        }
    }
    memcpy(out, r, sizeof r);
}

// m * v.
inline void glkTransform4(const float* m, const float* v, float* out) {
    float r[4];
    for (int row = 0; row < 4; ++row) {
        r[row] = m[0 * 4 + row] * v[0] + m[1 * 4 + row] * v[1] + m[2 * 4 + row] * v[2] +
                 m[3 * 4 + row] * v[3];
    }
    memcpy(out, r, sizeof r);
}

// The normal matrix of a modelview: the inverse transpose of its upper left
// three by three, column-major. The identity for one with no inverse, which is
// what GLKMatrix3InvertAndTranspose answers. ES 1.1's lighting takes a normal
// through the same (gles_bridge.mm).
inline void glkNormalMatrix(const float* mv, float* out) {
    const float a = mv[0], b = mv[4], c = mv[8];
    const float d = mv[1], e = mv[5], f = mv[9];
    const float g = mv[2], h = mv[6], i = mv[10];
    const float co00 = e * i - f * h, co01 = f * g - d * i, co02 = d * h - e * g;
    const float det = a * co00 + b * co01 + c * co02;
    if (det == 0.0f || !std::isfinite(det)) {
        const float identity[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
        memcpy(out, identity, sizeof identity);
        return;
    }
    const float s = 1.0f / det;
    // The inverse transpose is the cofactors over the determinant, cofactor
    // (row, column) at (row, column). Rows here are the matrix's rows, so
    // column-major puts cofactor (r, c) at out[c * 3 + r].
    out[0] = co00 * s;
    out[3] = co01 * s;
    out[6] = co02 * s;
    out[1] = (c * h - b * i) * s;
    out[4] = (a * i - c * g) * s;
    out[7] = (b * g - a * h) * s;
    out[2] = (b * f - c * e) * s;
    out[5] = (c * d - a * f) * s;
    out[8] = (a * e - b * d) * s;
}

}  // namespace ios32
