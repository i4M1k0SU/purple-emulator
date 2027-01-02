// GLSL ES 1.00 to Metal Shading Language. See ios32/glsl_msl.h for why this
// translates a linked pair rather than one shader at a time.
//
// The translator is rust/crates/ios32-glsl: a real parser rather than a set of
// regular expressions, so that anything outside the subset is a named error at
// translation time and never a shader that compiles and draws something
// subtly wrong. What is here is its door: the sources and the bound names go
// over as bytes with their lengths, and the program that comes back is copied
// field for field into the one the callers know and freed. The C++
// translator the Rust was written from stood in this file while the part
// moved and is deleted; what it answered is on record
// (tests/frozen/glsl.txt, tests/shaders/edge/expected.tsv).
#include "ios32/glsl_msl.h"

#include "ios32/rust/glsl.h"

namespace ios32 {

GlslProgram glslTranslate(const std::string& vertex_src, const std::string& fragment_src,
                          const std::map<std::string, int>& bound_attribs) {
    // A std::map is in the order of its keys' bytes, which is the order the
    // ABI asks for.
    std::vector<Ios32GlslBound> bound;
    bound.reserve(bound_attribs.size());
    for (const auto& [name, location] : bound_attribs)
        bound.push_back({reinterpret_cast<const uint8_t*>(name.data()), name.size(), location});
    const Ios32GlslProgram* r = ios32_glsl_translate(
        reinterpret_cast<const uint8_t*>(vertex_src.data()), vertex_src.size(),
        reinterpret_cast<const uint8_t*>(fragment_src.data()), fragment_src.size(), bound.data(),
        bound.size());
    auto text = [](const Ios32GlslBytes& b) {
        return b.len ? std::string(reinterpret_cast<const char*>(b.data), b.len) : std::string();
    };
    GlslProgram prog;
    prog.ok = r->ok;
    prog.error = text(r->error);
    prog.msl = text(r->msl);
    prog.attributes.reserve(r->attribute_count);
    for (size_t i = 0; i < r->attribute_count; ++i) {
        const Ios32GlslAttribute& from = r->attributes[i];
        GlslAttribute a;
        a.name = text(from.name);
        a.index = from.index;
        a.components = from.components;
        a.locations = from.locations;
        a.active = from.active;
        prog.attributes.push_back(std::move(a));
    }
    prog.uniforms.reserve(r->uniform_count);
    for (size_t i = 0; i < r->uniform_count; ++i) {
        const Ios32GlslUniform& from = r->uniforms[i];
        GlslUniform u;
        u.name = text(from.name);
        u.offset = from.offset;
        u.size = from.size;
        u.components = from.components;
        u.array_len = from.array_len;
        u.listed = from.listed;
        u.is_array = from.is_array;
        u.is_matrix = from.is_matrix;
        u.is_int = from.is_int;
        u.is_bool = from.is_bool;
        u.is_sampler = from.is_sampler;
        u.is_cube = from.is_cube;
        u.is_shadow = from.is_shadow;
        u.sampler_index = from.sampler_index;
        u.sampler_elements = from.sampler_elements;
        u.in_vertex = from.in_vertex;
        u.in_fragment = from.in_fragment;
        prog.uniforms.push_back(std::move(u));
    }
    prog.uniform_size = r->uniform_size;
    prog.sampler_count = r->sampler_count;
    prog.uses_discard = r->uses_discard;
    prog.uses_point_coord = r->uses_point_coord;
    prog.uses_flat = r->uses_flat;
    prog.unwritten_varyings.reserve(r->unwritten_varying_count);
    for (size_t i = 0; i < r->unwritten_varying_count; ++i)
        prog.unwritten_varyings.push_back(text(r->unwritten_varyings[i]));
    ios32_glsl_program_free(r);
    return prog;
}

}  // namespace ios32
