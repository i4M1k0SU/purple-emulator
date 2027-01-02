// The Rust core's C ABI: the GLSL ES 1.00 to MSL translator
// (rust/crates/ios32-glsl).
//
// Not called from where a program is linked: ios32/glsl_msl.h is what that
// includes, and ios32::glslTranslate comes here for every pair.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Bytes a program owns: a text or a name, with no NUL after it. `data` is
// null when `len` is zero.
typedef struct Ios32GlslBytes {
    const uint8_t* data;
    size_t len;
} Ios32GlslBytes;

// One glBindAttribLocation: a name and the location it was bound to. An array
// of these is sorted by the bytes of the names, as std::map keeps them, with
// no name twice.
typedef struct Ios32GlslBound {
    const uint8_t* name;
    size_t name_len;
    int32_t location;
} Ios32GlslBound;

// The fields of ios32::GlslAttribute, in its order.
typedef struct Ios32GlslAttribute {
    Ios32GlslBytes name;
    int32_t index;
    int32_t components;
    int32_t locations;
    bool active;
} Ios32GlslAttribute;

// The fields of ios32::GlslUniform, in its order.
typedef struct Ios32GlslUniform {
    Ios32GlslBytes name;
    uint32_t offset;
    uint32_t size;
    int32_t components;
    int32_t array_len;
    int32_t listed;
    bool is_array;
    bool is_matrix;
    bool is_int;
    bool is_bool;
    bool is_sampler;
    bool is_cube;
    bool is_shadow;
    int32_t sampler_index;
    uint32_t sampler_elements;
    bool in_vertex;
    bool in_fragment;
} Ios32GlslUniform;

// The fields of ios32::GlslProgram, in its order. Every pointer is the
// program's own and is good until ios32_glsl_program_free; an array pointer is
// null when its count is zero.
typedef struct Ios32GlslProgram {
    bool ok;
    Ios32GlslBytes error;
    Ios32GlslBytes msl;
    const Ios32GlslAttribute* attributes;
    size_t attribute_count;
    const Ios32GlslUniform* uniforms;
    size_t uniform_count;
    uint32_t uniform_size;
    int32_t sampler_count;
    bool uses_discard;
    bool uses_point_coord;
    bool uses_flat;
    const Ios32GlslBytes* unwritten_varyings;
    size_t unwritten_varying_count;
} Ios32GlslProgram;

// Translates a vertex and a fragment shader as one program. Never null: a
// pair that is refused is a program whose `ok` is false, whose `error` says
// why in the words the C++ translator used, and whose other fields are as far
// as the translation got. A source is bytes, of any kind, and may be null when
// its length is zero; so may `bound`. The caller frees what is returned.
const Ios32GlslProgram* ios32_glsl_translate(const uint8_t* vertex_src, size_t vertex_len,
                                             const uint8_t* fragment_src, size_t fragment_len,
                                             const Ios32GlslBound* bound, size_t bound_count);

// Frees a program ios32_glsl_translate returned, once. Null does nothing.
void ios32_glsl_program_free(const Ios32GlslProgram* program);

#ifdef __cplusplus
}  // extern "C"
#endif
