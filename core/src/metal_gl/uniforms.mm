// Part of core/src/metal_gl.mm: what the glUniform calls set, and which of them a uniform takes.
// GL sets uniforms whenever it likes and the values persist across draws, so
// what is written here is the program's shadow copy of the uniform buffer, and
// the buffer the GPU reads is filled from it at draw time.

// Which of the glUniform calls it is: what an element is handed over as.
enum class UniformCall { kFloats, kInts, kMatrices };

// Where one of them writes.
struct UniformTarget {
    Prog* program = nullptr;
    const GlslUniform* uniform = nullptr;
    int element = 0;     // the first it sets
    GLsizei count = 0;   // and how many, none of them past the array's end
};

// Whether the first element is set of a call that brings several to a uniform
// that is no array. IOS32_FIRST_UNIFORM_OF_MANY=0 sets none, as iOS 9 does.
static bool firstOfTooManyIsSet() {
    static const bool on = [] {
        const char* v = getenv("IOS32_FIRST_UNIFORM_OF_MANY");
        return !(v && *v == '0');
    }();
    return on;
}

// Finds what a glUniform call of `count` elements of `components` each sets, or
// refuses it as an iPhone 5 did (devprobe's fw.gles.uniform.set lines):
// with no program in use, whatever the location; then nothing at -1, whatever
// the rest; GL_INVALID_VALUE for a count below zero; and
// GL_INVALID_OPERATION for a location that is no uniform's, a matrix's
// column but the first, and a call that is not the one for the uniform's type.
// A bool is set by the calls for a float and for an int alike, and a sampler by
// glUniform1i and glUniform1iv alone. What is past the end of an array is passed
// over.
//
// A count of more than one for what is not an array is the same error, and the
// phone set nothing, whichever SDK the app was linked with. Here the first is
// set. A game of the iPad's first year gives glUniformMatrix4fv the sixteen
// floats of its one matrix as the count; it was sold for systems that took
// that, and with the matrix left nought it draws nothing at all.
//
// A call that is refused changes nothing, and a guest can rely on it: a
// float set with glUniform1i keeps what it had, where writing the integer's bits
// made it nought.
bool uniformToSet(GLint location, GLsizei count, UniformCall call, int components,
                  UniformTarget* out) {
    State& s = S();
    auto it = s.programs.find(C().program);
    if (it == s.programs.end() || !it->second.linked) {
        setError(GL_INVALID_OPERATION);
        return false;
    }
    if (location == -1) return false;
    if (count < 0) { setError(GL_INVALID_VALUE); return false; }
    Prog& p = it->second;
    if (location < 0 || location >= (GLint)p.locs.size() || p.locs[location].column) {
        setError(GL_INVALID_OPERATION);
        return false;
    }
    const Loc& l = p.locs[location];
    const GlslUniform& u = p.t.uniforms[l.uniform];
    bool fits;
    if (u.is_sampler) {
        fits = call == UniformCall::kInts && components == 1;
    } else if (u.is_matrix || call == UniformCall::kMatrices) {
        fits = u.is_matrix && call == UniformCall::kMatrices && components == u.components;
    } else {
        fits = components == u.components &&
               (u.is_bool || u.is_int == (call == UniformCall::kInts));
    }
    if (!fits) {
        setError(GL_INVALID_OPERATION);
        return false;
    }
    if (count > 1 && !u.is_array) {
        setError(GL_INVALID_OPERATION);
        if (!firstOfTooManyIsSet()) return false;
    }
    *out = {&p, &u, l.element, std::min<GLsizei>(count, u.array_len - l.element)};
    return out->count > 0;
}

// The bytes of one element of the uniform in the shadow copy. The distance from
// one to the next is Metal's to choose and not GL's: a vec3 array is twelve
// bytes to the element in the guest's copy and sixteen in the buffer the GPU
// reads.
uint8_t* uniformElement(const UniformTarget& t, GLsizei e) {
    const GlslUniform& u = *t.uniform;
    return t.program->udata.data() + u.offset + u.size / u.array_len * (t.element + e);
}

// GL hands over `count` elements of `comps` floats or integers each, packed end
// to end, and they are placed one element at a time because the buffer they go
// into does not pack them the same way. A GLSL int is four bytes there exactly
// as a float is, so the two go in alike; a bool is kept as an int that is
// nought or one, whichever call sets it.
template <typename T>
void setUniform(GLint location, GLsizei count, UniformCall call, int comps, const T* value) {
    UniformTarget t;
    if (!value || !uniformToSet(location, count, call, comps, &t)) return;
    if (t.uniform->is_sampler) {
        // A sampler uniform names a texture unit rather than holding a value.
        // Consecutive elements of a sampler array take consecutive Metal
        // slots, which is how the translator hands them out.
        for (GLsizei e = 0; e < t.count; ++e) {
            const int slot = t.uniform->sampler_index + t.element + e;
            if (slot < 0 || slot >= (int)t.program->sampler_unit.size()) break;
            t.program->sampler_unit[slot] = (int)value[e];
        }
        return;
    }
    // The copy the GPU reads is stale from here. See Prog::udata_gen.
    ++t.program->udata_gen;
    for (GLsizei e = 0; e < t.count; ++e, value += comps) {
        uint8_t* to = uniformElement(t, e);
        if (!t.uniform->is_bool) {
            memcpy(to, value, (size_t)comps * 4);
            continue;
        }
        for (int c = 0; c < comps; ++c) {
            const int32_t on = value[c] != 0;
            memcpy(to + c * 4, &on, 4);
        }
    }
}

void setUniformFloats(GLint location, GLsizei count, int comps, const GLfloat* value) {
    setUniform(location, count, UniformCall::kFloats, comps, value);
}

void setUniformInts(GLint location, GLsizei count, int comps, const GLint* value) {
    setUniform(location, count, UniformCall::kInts, comps, value);
}

// Square matrices, `order` columns of as many rows. A GLSL mat3 is nine floats
// end to end and a Metal float3x3 is three columns each rounded up to sixteen
// bytes: copied whole, the second column was four bytes early and the third
// eight, which shears every normal and every texture matrix the guest sets
// rather than losing them outright -- a much quieter failure than it deserves
// to be. The other two are the same bytes in both.
//
// ES 2.0 takes no transposed matrix: the device refused one with
// GL_INVALID_VALUE and kept the matrix it had.
void setUniformMatrices(GLint location, GLsizei count, int order, GLboolean transpose,
                        const GLfloat* value) {
    if (transpose && location != -1) { setError(GL_INVALID_VALUE); return; }
    UniformTarget t;
    if (!value || !uniformToSet(location, count, UniformCall::kMatrices, order * order, &t)) return;
    ++t.program->udata_gen;
    const int column = uniformColumnStride(*t.uniform);
    for (GLsizei m = 0; m < t.count; ++m) {
        uint8_t* to = uniformElement(t, m);
        for (int c = 0; c < order; ++c, value += order)
            memcpy(to + c * column, value, (size_t)order * 4);
    }
}
