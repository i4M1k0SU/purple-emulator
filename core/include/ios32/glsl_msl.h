// GLSL ES 1.00 to Metal Shading Language.
//
// This translates a *linked program*, not a shader, and that is the whole
// design. OpenGL ES lets the two stages be compiled apart and only checks that
// they agree at link time; Metal has no link step at all, so the varyings have
// to be a single struct that both entry points name, the uniforms of both
// stages have to share one buffer at one set of offsets, and the attribute
// numbering has to be decided before either function is written. None of that
// can be settled while looking at one shader.
//
// What comes back is therefore the pair already reconciled: one MSL source
// holding both entry points, plus the reflection the GL state machine needs to
// answer glGetUniformLocation, build a vertex descriptor, and place a
// glUniform4fv into the right bytes.
//
// The subset is GLSL ES 1.00 -- the only version 32-bit iOS ever shipped, so
// there is no later syntax to worry about. Anything outside it is reported as
// an error rather than guessed at: a shader that silently loses a statement
// draws something almost right, which is far more expensive to chase than one
// that refuses to link.
#pragma once

#include <cstdint>
#include <map>
#include <string>
#include <vector>

namespace ios32 {

// A vertex attribute, as the vertex descriptor and glVertexAttribPointer see
// it. `index` is the GL attribute location -- honouring glBindAttribLocation
// when the guest called it, and assigned in declaration order otherwise. It is
// -1 for one nothing reads that was left out to make room for the others.
struct GlslAttribute {
    std::string name;
    int index = 0;
    // Component count of the declared type, all of a matrix's; a vec4 attribute
    // fed by a 2-float pointer is legal in GL, so this is what the shader
    // wants, not what the guest supplies.
    int components = 4;
    // How many locations in a row it takes from `index` on: a matrix one for
    // each column, each an array and a constant of its own, and anything else
    // one.
    int locations = 1;
    // Whether the vertex stage reads it. A declaration nothing reads is gone
    // by the time a driver has linked the program: it is not enumerated and
    // its location is -1, as with a uniform. It still has its `index` and its
    // place in the vertex input here, which are decided before the reads are
    // known and cost nothing.
    bool active = false;
};

// One uniform, resolved to a byte range in the single uniform buffer. Samplers
// are not in that buffer -- they carry a texture slot instead -- but they share
// the location space because glGetUniformLocation does not distinguish them.
struct GlslUniform {
    // As GL has it but for the "[0]" an array is listed with. A member of a
    // struct uniform is one of these for each element of the arrays the
    // struct is in: `light[1].ambient`.
    std::string name;
    uint32_t offset = 0;      // byte offset into the uniform buffer
    uint32_t size = 0;        // bytes occupied, including array elements
    int components = 1;       // 1, 2, 3, 4, or 16 for mat4 / 9 for mat3
    int array_len = 1;        // elements declared, which is what is held
    // How many of them GL lists: up to the last one a constant index reads,
    // all of them where an index is not a constant, and none of a uniform
    // nothing reads.
    int listed = 0;
    bool is_array = false;    // declared as an array, of one or of more
    bool is_matrix = false;
    bool is_int = false;
    // A bool or a vector of them, which is kept as integers.
    bool is_bool = false;
    bool is_sampler = false;
    // A samplerCube rather than a sampler2D. The two read different bindings --
    // a GL unit holds one texture per target, not one texture -- and in Metal
    // they are different types, so a draw that put a texture2d where the shader
    // declared a texturecube would not sample the wrong picture, it would be a
    // pipeline the driver refuses.
    bool is_cube = false;
    // A sampler2DShadow (GL_EXT_shadow_samplers), which Metal declares as a
    // depth2d: the texture bound to it has to be a depth texture for the same
    // reason a cube map has to be a cube.
    bool is_shadow = false;
    int sampler_index = -1;   // Metal texture/sampler slot, samplers only
    // A sampler array (`uniform sampler2D tex[4];`) is one uniform with
    // `array_len` elements, as GL reports it, and each element is a binding of
    // its own: element i is at slot `sampler_index + i`. GLSL ES indexes such
    // an array by constants only, so which elements a program reads is known
    // when it is translated, and this has a bit for each one that is -- the
    // others are declared and need no texture. A sampler that is not an array
    // has bit 0 set whether or not anything reads it.
    uint32_t sampler_elements = 0;
    // Which stages read it. A uniform only the fragment stage uses still lives
    // in the shared buffer, but knowing this lets the backend skip binding the
    // buffer to a stage that never reads it.
    bool in_vertex = false;
    bool in_fragment = false;
};

struct GlslProgram {
    bool ok = false;
    std::string error;        // empty iff ok

    std::string msl;          // both entry points, ios32_vs and ios32_fs
    std::vector<GlslAttribute> attributes;
    std::vector<GlslUniform> uniforms;
    uint32_t uniform_size = 0;
    int sampler_count = 0;

    // True when the fragment stage can kill a pixel, which Metal has to be told
    // about separately for the depth-write optimisation to stay correct.
    bool uses_discard = false;

    // True when the fragment stage reads gl_PointCoord or takes dFdy. Its entry
    // point then takes a float at fragment buffer one, which the backend sets
    // non-zero for a texture target: the point's t has to be turned over on
    // one target and dFdy's sign on the other. The name is the first of them.
    bool uses_point_coord = false;

    // True when a varying has one value a primitive, GL_FLAT's colour, which
    // Metal takes from the primitive's first vertex and ES 1.1 from its last.
    bool uses_flat = false;

    // Varyings the fragment shader reads that the vertex shader never declares,
    // which is a program OpenGL ES refuses to link:
    //
    //     ERROR: Input of fragment shader 'vUV' not written by
    //     vertex shader
    //
    // Reported rather than refused here, because this is a fact about the pair
    // and the decision belongs to whoever is standing in for glLinkProgram --
    // translating the pair is still perfectly possible, and the shader tests
    // check exactly that. See linkProgram in metal_gl.mm.
    //
    // Only reads count. GL permits a vertex shader to declare varyings the
    // fragment shader ignores, and permits the fragment shader to declare one
    // it never uses; what it refuses is a fragment shader that reads a value
    // nothing upstream produces.
    std::vector<std::string> unwritten_varyings;
};

// `bound_attribs` carries the glBindAttribLocation calls the guest made before
// linking; names not in it are numbered around whatever it fixes, and a
// program whose attributes do not fit GL's sixteen locations is refused.
//
// The translator is Rust, rust/crates/ios32-glsl, reached through
// ios32/rust/glsl.h; core/src/glsl_msl.cpp is the call and the copying of
// what comes back, and nothing else.
GlslProgram glslTranslate(const std::string& vertex_src, const std::string& fragment_src,
                          const std::map<std::string, int>& bound_attribs);

}  // namespace ios32
