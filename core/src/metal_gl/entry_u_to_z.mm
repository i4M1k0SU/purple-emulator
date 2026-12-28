// Part of core/src/metal_gl.mm: the entry points: uniforms, vertex attributes, and the ES 2.0 names that came after.
namespace {

// Writes into the program's shadow copy of the uniform buffer. GL sets uniforms
// whenever it likes and the values persist across draws, so the buffer the GPU
// reads is filled from this at draw time rather than here.
uint8_t* uniformSlot(GLint location, int want_components, bool sampler_ok, int* out_index) {
    State& s = S();
    auto it = s.programs.find(C().program);
    if (it == s.programs.end() || !it->second.linked) { setError(GL_INVALID_OPERATION); return nullptr; }
    Prog& p = it->second;
    if (location < 0 || location >= (GLint)p.locs.size()) return nullptr;
    const Loc& l = p.locs[location];
    const GlslUniform& u = p.t.uniforms[l.uniform];
    if (out_index) *out_index = l.uniform;
    if (u.is_sampler) {
        if (!sampler_ok) setError(GL_INVALID_OPERATION);
        return nullptr;
    }
    (void)want_components;
    uint32_t stride = u.array_len > 1 ? u.size / u.array_len : u.size;
    uint32_t off = u.offset + stride * l.element;
    if (off + 4 > p.udata.size()) return nullptr;
    // The caller is about to write through this, so the copy the GPU reads is
    // stale from here. See Prog::udata_gen -- the one reader that only reads,
    // glGetUniformiv, pays a single extra upload for it and nothing else.
    ++p.udata_gen;
    return p.udata.data() + off;
}

// The same resolution, told in the two extra terms an array write needs. The
// distance between elements is Metal's to choose and not GL's -- a vec3 array
// is twelve bytes to the element in the guest's copy and sixteen in the buffer
// the GPU reads -- and the room left over matters because the element count is
// the guest's word and nothing else bounds what it asks to be written.
struct UniformRange {
    uint8_t* data = nullptr;
    uint32_t stride = 0;
    uint32_t avail = 0;
};

bool uniformRange(GLint location, UniformRange* out) {
    State& s = S();
    auto it = s.programs.find(C().program);
    if (it == s.programs.end() || !it->second.linked) {
        setError(GL_INVALID_OPERATION);
        return false;
    }
    Prog& p = it->second;
    if (location < 0 || location >= (GLint)p.locs.size()) return false;
    const Loc& l = p.locs[location];
    const GlslUniform& u = p.t.uniforms[l.uniform];
    if (u.is_sampler) { setError(GL_INVALID_OPERATION); return false; }
    uint32_t stride = u.array_len > 1 ? u.size / u.array_len : u.size;
    uint32_t off = u.offset + stride * l.element;
    if (off >= p.udata.size()) return false;
    ++p.udata_gen;  // written through; see uniformSlot
    out->data = p.udata.data() + off;
    out->stride = stride ? stride : 4;
    out->avail = (uint32_t)p.udata.size() - off;
    return true;
}

// GL hands over `count` elements of `comps` floats each, packed end to end.
// They are placed one element at a time because the buffer they are going into
// does not pack them the same way.
void setUniformFloats(GLint location, GLsizei count, int comps, const GLfloat* value) {
    UniformRange r;
    if (!value || count <= 0 || !uniformRange(location, &r)) return;
    uint32_t bytes = (uint32_t)comps * 4;
    for (GLsizei e = 0; e < count; ++e) {
        uint32_t off = (uint32_t)e * r.stride;
        if (off + bytes > r.avail) break;
        memcpy(r.data + off, value + (size_t)e * comps, bytes);
    }
}

// The same for the integer forms. A GLSL int is four bytes in the buffer the
// GPU reads, exactly as a float is, so the bytes go in the same way -- and only
// the sampler case is different. `glUniform1iv` on a sampler array is how a
// program with several textures is told which unit each of them is on, and the
// float path answers GL_INVALID_OPERATION for a sampler, which would leave
// every one of them on unit zero.
void setUniformInts(GLint location, GLsizei count, int comps, const GLint* value) {
    if (!value || count <= 0) return;
    State& s = S();
    auto it = s.programs.find(C().program);
    if (it != s.programs.end() && it->second.linked && location >= 0 &&
        location < (GLint)it->second.locs.size()) {
        Prog& p = it->second;
        const Loc& l = p.locs[location];
        const GlslUniform& u = p.t.uniforms[l.uniform];
        if (u.is_sampler) {
            // A sampler is one int wide whatever else is true, so any other
            // width is the guest naming the wrong uniform.
            if (comps != 1) { setError(GL_INVALID_OPERATION); return; }
            // Consecutive elements of a sampler array take consecutive Metal
            // slots, which is how the translator hands them out.
            for (GLsizei e = 0; e < count; ++e) {
                const int slot = u.sampler_index + l.element + e;
                if (u.sampler_index < 0 || slot < 0 ||
                    slot >= (int)p.sampler_unit.size())
                    break;
                p.sampler_unit[slot] = value[e];
            }
            return;
        }
    }
    UniformRange r;
    if (!uniformRange(location, &r)) return;
    const uint32_t bytes = (uint32_t)comps * 4;
    for (GLsizei e = 0; e < count; ++e) {
        const uint32_t off = (uint32_t)e * r.stride;
        if (off + bytes > r.avail) break;
        memcpy(r.data + off, value + (size_t)e * comps, bytes);
    }
}

}  // namespace

void ios32_glUniform1f(GLint location, GLfloat v0) {
    FORWARD_IF_GL(glUniform1f(location, v0));
    if (uint8_t* d = uniformSlot(location, 1, false, nullptr)) memcpy(d, &v0, 4);
}

void ios32_glUniform1fv(GLint location, GLsizei count, const GLfloat* value) {
    FORWARD_IF_GL(glUniform1fv(location, count, value));
    setUniformFloats(location, count, 1, value);
}

void ios32_glUniform1i(GLint location, GLint v0) {
    FORWARD_IF_GL(glUniform1i(location, v0));
    State& s = S();
    int idx = -1;
    uint8_t* d = uniformSlot(location, 1, true, &idx);
    if (d) { memcpy(d, &v0, 4); return; }
    // A sampler uniform names a texture unit rather than holding a value.
    if (idx < 0) return;
    auto it = s.programs.find(C().program);
    if (it == s.programs.end()) return;
    const GlslUniform& u = it->second.t.uniforms[idx];
    // The location's own element: `tex[1]` of a sampler array is the slot
    // after the array's first, and setting it must leave `tex[0]` alone.
    const int slot = u.sampler_index + it->second.locs[location].element;
    if (u.is_sampler && u.sampler_index >= 0 && slot < (int)it->second.sampler_unit.size())
        it->second.sampler_unit[slot] = v0;
}

void ios32_glUniform1iv(GLint location, GLsizei count, const GLint* value) {
    FORWARD_IF_GL(glUniform1iv(location, count, value));
    setUniformInts(location, count, 1, value);
}

// The scalar forms are one element of the vector forms. Five of them --
// 2f, 4f, 2i, 3i, 4i -- had no entry here and no redirect in gl_dispatch.h, so
// the bridge's calls reached OpenGL ES itself, which with no EAGL context
// current drops them. A guest that sets a colour uniform with glUniform4f
// before every draw, and multiplies its vertex colour by it, had every draw
// come out with an alpha of zero on a screen that measured right in every other
// respect.
void ios32_glUniform2f(GLint location, GLfloat v0, GLfloat v1) {
    FORWARD_IF_GL(glUniform2f(location, v0, v1));
    const GLfloat v[2] = {v0, v1};
    setUniformFloats(location, 1, 2, v);
}

void ios32_glUniform4f(GLint location, GLfloat v0, GLfloat v1, GLfloat v2, GLfloat v3) {
    FORWARD_IF_GL(glUniform4f(location, v0, v1, v2, v3));
    const GLfloat v[4] = {v0, v1, v2, v3};
    setUniformFloats(location, 1, 4, v);
}

void ios32_glUniform2i(GLint location, GLint v0, GLint v1) {
    FORWARD_IF_GL(glUniform2i(location, v0, v1));
    const GLint v[2] = {v0, v1};
    setUniformInts(location, 1, 2, v);
}

void ios32_glUniform3i(GLint location, GLint v0, GLint v1, GLint v2) {
    FORWARD_IF_GL(glUniform3i(location, v0, v1, v2));
    const GLint v[3] = {v0, v1, v2};
    setUniformInts(location, 1, 3, v);
}

void ios32_glUniform4i(GLint location, GLint v0, GLint v1, GLint v2, GLint v3) {
    FORWARD_IF_GL(glUniform4i(location, v0, v1, v2, v3));
    const GLint v[4] = {v0, v1, v2, v3};
    setUniformInts(location, 1, 4, v);
}

void ios32_glUniform2fv(GLint location, GLsizei count, const GLfloat* value) {
    FORWARD_IF_GL(glUniform2fv(location, count, value));
    setUniformFloats(location, count, 2, value);
}

void ios32_glUniform2iv(GLint location, GLsizei count, const GLint* value) {
    FORWARD_IF_GL(glUniform2iv(location, count, value));
    setUniformInts(location, count, 2, value);
}

void ios32_glUniform3f(GLint location, GLfloat v0, GLfloat v1, GLfloat v2) {
    FORWARD_IF_GL(glUniform3f(location, v0, v1, v2));
    if (uint8_t* d = uniformSlot(location, 3, false, nullptr)) {
        float v[3] = {v0, v1, v2};
        memcpy(d, v, sizeof v);
    }
}

void ios32_glUniform3fv(GLint location, GLsizei count, const GLfloat* value) {
    FORWARD_IF_GL(glUniform3fv(location, count, value));
    setUniformFloats(location, count, 3, value);
}

void ios32_glUniform3iv(GLint location, GLsizei count, const GLint* value) {
    FORWARD_IF_GL(glUniform3iv(location, count, value));
    setUniformInts(location, count, 3, value);
}

void ios32_glUniform4fv(GLint location, GLsizei count, const GLfloat* value) {
    FORWARD_IF_GL(glUniform4fv(location, count, value));
    setUniformFloats(location, count, 4, value);
}

void ios32_glUniform4iv(GLint location, GLsizei count, const GLint* value) {
    FORWARD_IF_GL(glUniform4iv(location, count, value));
    setUniformInts(location, count, 4, value);
}

void ios32_glUniformMatrix3fv(GLint location, GLsizei count, GLboolean transpose,
                              const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix3fv(location, count, transpose, value));
    UniformRange r;
    if (!value || count <= 0 || !uniformRange(location, &r)) return;
    // A GLSL mat3 is nine floats end to end and a Metal float3x3 is three
    // columns each rounded up to sixteen bytes. Copying the block whole puts
    // the second column four bytes early and the third eight, which shears
    // every normal and every texture matrix the guest sets rather than losing
    // them outright -- a much quieter failure than it deserves to be.
    for (GLsizei m = 0; m < count; ++m) {
        uint32_t base = (uint32_t)m * r.stride;
        if (base + 48 > r.avail) break;
        for (int c = 0; c < 3; ++c) {
            for (int row = 0; row < 3; ++row) {
                const GLfloat* from = transpose ? &value[m * 9 + row * 3 + c]
                                                : &value[m * 9 + c * 3 + row];
                memcpy(r.data + base + c * 16 + row * 4, from, 4);
            }
        }
    }
}

void ios32_glUniformMatrix4fv(GLint location, GLsizei count, GLboolean transpose,
                              const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix4fv(location, count, transpose, value));
    UniformRange r;
    if (!value || count <= 0 || !uniformRange(location, &r)) return;
    // A GLSL mat4 and a Metal float4x4 are the same sixty-four bytes, so unlike
    // the mat3 above an element crosses whole. What it does need is that
    // function's bound: the count is the guest's word, and until the ES 1.1
    // matrix palette arrived every matrix uniform here was one, so writing
    // `count` of them past a slot only checked to hold four bytes had never
    // been asked to overflow anything.
    for (GLsizei m = 0; m < count; ++m) {
        uint32_t base = (uint32_t)m * r.stride;
        if (base + 64 > r.avail) break;
        if (transpose) {
            // GL ES 2.0 forbids this, but obeying it costs less than the bug a
            // silently ignored flag would cause if some app did it anyway.
            for (int c = 0; c < 4; ++c)
                for (int row = 0; row < 4; ++row)
                    memcpy(r.data + base + (c * 4 + row) * 4, &value[m * 16 + row * 4 + c], 4);
        } else {
            memcpy(r.data + base, &value[m * 16], 64);
        }
    }
}

void ios32_glUseProgram(GLuint program) {
    FORWARD_IF_GL(glUseProgram(program));
    // A name that is no program is refused and the program in use stays: a
    // shader's GL_INVALID_OPERATION, and one that is nothing at all
    // GL_INVALID_VALUE, as the device answered 999. A program that did not
    // link is still taken, as it was here: what this side failed to translate
    // the device linked, and its draws are refused at the draw, "draw with
    // no linked program", rather than drawn with the program before it.
    if (program && !S().programs.count(program)) {
        setError(S().shaders.count(program) ? GL_INVALID_OPERATION : GL_INVALID_VALUE);
        return;
    }
    C().program = program;
}

void ios32_glValidateProgram(GLuint program) {
    FORWARD_IF_GL(glValidateProgram(program));
    // GL's validation asks whether the program could be executed against the
    // state that is set right now -- the samplers, the enabled arrays -- and
    // records the answer for glGetProgramiv to read. There is nothing here it
    // could ask: this backend builds its pipeline at the draw and refuses it
    // there, with the reason, if the state does not fit. So GL_VALIDATE_STATUS
    // stays the link status, which is what glGetProgramiv already answered
    // before this existed -- and what was missing was only the call that lets a
    // guest ask.
    if (S().programs.find(program) == S().programs.end()) setError(GL_INVALID_VALUE);
}

// The constant an attribute reads when its array is switched off. GL keeps one
// per attribute whether or not any program uses it, and the draw path picks it
// up in the branch that used to write (0,0,0,1) unconditionally.
void ios32_glVertexAttrib4f(GLuint index, GLfloat x, GLfloat y, GLfloat z, GLfloat w) {
    FORWARD_IF_GL(glVertexAttrib4f(index, x, y, z, w));
    if (index >= 16) { setError(GL_INVALID_VALUE); return; }
    Attrib& a = C().attribs[index];
    a.constant[0] = x;
    a.constant[1] = y;
    a.constant[2] = z;
    a.constant[3] = w;
}

void ios32_glVertexAttrib4fv(GLuint index, const GLfloat* v) {
    FORWARD_IF_GL(glVertexAttrib4fv(index, v));
    if (index >= 16) { setError(GL_INVALID_VALUE); return; }
    if (!v) return;
    memcpy(C().attribs[index].constant, v, sizeof(float) * 4);
}

void ios32_glVertexAttribPointer(GLuint index, GLint size, GLenum type, GLboolean normalized,
                                 GLsizei stride, const void* pointer) {
    FORWARD_IF_GL(glVertexAttribPointer(index, size, type, normalized, stride, pointer));
    if (index >= 16) { setError(GL_INVALID_VALUE); return; }
    Attrib& a = C().attribs[index];
    a.size = size;
    a.type = type;
    a.normalized = normalized != GL_FALSE;
    a.stride = stride;
    a.ptr = (const uint8_t*)pointer;
    // With a buffer bound the pointer is an offset into it, and stays one.
    a.buffer = C().array_buffer;
}

void ios32_glViewport(GLint x, GLint y, GLsizei width, GLsizei height) {
    FORWARD_IF_GL(glViewport(x, y, width, height));
    // A negative width or height is GL_INVALID_VALUE and the viewport stays,
    // as the device answered -1. It was taken, and the draws after it went
    // through a viewport of no size the guest could have meant.
    if (width < 0 || height < 0) {
        setError(GL_INVALID_VALUE);
        return;
    }
    C().viewport[0] = x;
    C().viewport[1] = y;
    C().viewport[2] = width;
    C().viewport[3] = height;
    applyViewportAndScissor();
}


// ---- the rest of ES 2.0, and the extensions an ES 2.0 app of the time used
//
// What the GL census found the guests calling that neither arm answered. Each
// is the framework function on the GL arm; on this one it is the piece of
// state it names, and where Metal has no such thing -- a sample coverage, a
// shader compiler to release -- the state is kept so that asking for it back
// answers what was set.

void ios32_glDepthRangef(GLfloat n, GLfloat f) {
    FORWARD_IF_GL(glDepthRangef(n, f));
    // Clamped, as GL clamps it, and applied where the viewport is: Metal maps
    // normalised depth through the viewport's znear and zfar, which is what
    // GL's depth range is.
    C().depth_range[0] = std::min(std::max(n, 0.0f), 1.0f);
    C().depth_range[1] = std::min(std::max(f, 0.0f), 1.0f);
    applyViewportAndScissor();
}

void ios32_glBlendColor(GLfloat r, GLfloat g, GLfloat b, GLfloat a) {
    FORWARD_IF_GL(glBlendColor(r, g, b, a));
    C().blend_color[0] = r;
    C().blend_color[1] = g;
    C().blend_color[2] = b;
    C().blend_color[3] = a;
}

void ios32_glCopyTexImage2D(GLenum target, GLint level, GLenum internalformat, GLint x, GLint y,
                            GLsizei width, GLsizei height, GLint border) {
    FORWARD_IF_GL(glCopyTexImage2D(target, level, internalformat, x, y, width, height, border));
    if (border != 0 || width < 0 || height < 0) { setError(GL_INVALID_VALUE); return; }
    if (refusedByItsStorage(target)) return;
    // Storage of that size and format first, then the framebuffer copied into
    // it: what glCopyTexImage2D is, said as the two calls this file already
    // answers.
    ios32_glTexImage2D(target, level, (GLint)internalformat, width, height, 0, internalformat,
                       GL_UNSIGNED_BYTE, nullptr);
    ios32_glCopyTexSubImage2D(target, level, 0, 0, x, y, width, height);
}

void ios32_glUniformMatrix2fv(GLint location, GLsizei count, GLboolean transpose,
                              const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix2fv(location, count, transpose, value));
    UniformRange r;
    if (!value || count <= 0 || !uniformRange(location, &r)) return;
    // A GLSL mat2 is four floats and a Metal float2x2 two columns of two, the
    // same sixteen bytes in the same order.
    for (GLsizei m = 0; m < count; ++m) {
        const uint32_t base = (uint32_t)m * r.stride;
        if (base + 16 > r.avail) break;
        for (int c = 0; c < 2; ++c)
            for (int row = 0; row < 2; ++row)
                memcpy(r.data + base + c * 8 + row * 4,
                       transpose ? &value[m * 4 + row * 2 + c] : &value[m * 4 + c * 2 + row], 4);
    }
}

static Attrib* attribAt(GLuint index) {
    if (index >= 16) { setError(GL_INVALID_VALUE); return nullptr; }
    return &C().attribs[index];
}

void ios32_glGetVertexAttribPointerv(GLuint index, GLenum pname, void** pointer) {
    FORWARD_IF_GL(glGetVertexAttribPointerv(index, pname, pointer));
    Attrib* a = attribAt(index);
    if (!a || !pointer) return;
    if (pname != GL_VERTEX_ATTRIB_ARRAY_POINTER) { setError(GL_INVALID_ENUM); return; }
    *pointer = const_cast<uint8_t*>(a->ptr);
}

void ios32_glGetVertexAttribfv(GLuint index, GLenum pname, GLfloat* params) {
    FORWARD_IF_GL(glGetVertexAttribfv(index, pname, params));
    Attrib* a = attribAt(index);
    if (!a || !params) return;
    switch (pname) {
        case GL_CURRENT_VERTEX_ATTRIB: memcpy(params, a->constant, sizeof a->constant); return;
        case GL_VERTEX_ATTRIB_ARRAY_ENABLED: *params = a->enabled; return;
        case GL_VERTEX_ATTRIB_ARRAY_SIZE: *params = (GLfloat)a->size; return;
        case GL_VERTEX_ATTRIB_ARRAY_STRIDE: *params = (GLfloat)a->stride; return;
        case GL_VERTEX_ATTRIB_ARRAY_TYPE: *params = (GLfloat)a->type; return;
        case GL_VERTEX_ATTRIB_ARRAY_NORMALIZED: *params = a->normalized; return;
        case GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING: *params = (GLfloat)a->buffer; return;
        case GL_VERTEX_ATTRIB_ARRAY_DIVISOR: *params = (GLfloat)a->divisor; return;
        default: setError(GL_INVALID_ENUM); return;
    }
}

void ios32_glGetVertexAttribiv(GLuint index, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetVertexAttribiv(index, pname, params));
    if (!params) return;
    GLfloat f[4] = {0, 0, 0, 0};
    ios32_glGetVertexAttribfv(index, pname, f);
    const int n = pname == GL_CURRENT_VERTEX_ATTRIB ? 4 : 1;
    for (int i = 0; i < n; ++i) params[i] = (GLint)f[i];
}

void ios32_glVertexAttrib1f(GLuint index, GLfloat x) {
    FORWARD_IF_GL(glVertexAttrib1f(index, x));
    ios32_glVertexAttrib4f(index, x, 0.0f, 0.0f, 1.0f);
}
void ios32_glVertexAttrib2f(GLuint index, GLfloat x, GLfloat y) {
    FORWARD_IF_GL(glVertexAttrib2f(index, x, y));
    ios32_glVertexAttrib4f(index, x, y, 0.0f, 1.0f);
}
void ios32_glVertexAttrib3f(GLuint index, GLfloat x, GLfloat y, GLfloat z) {
    FORWARD_IF_GL(glVertexAttrib3f(index, x, y, z));
    ios32_glVertexAttrib4f(index, x, y, z, 1.0f);
}
void ios32_glVertexAttrib1fv(GLuint index, const GLfloat* v) {
    FORWARD_IF_GL(glVertexAttrib1fv(index, v));
    if (v) ios32_glVertexAttrib4f(index, v[0], 0.0f, 0.0f, 1.0f);
}
void ios32_glVertexAttrib2fv(GLuint index, const GLfloat* v) {
    FORWARD_IF_GL(glVertexAttrib2fv(index, v));
    if (v) ios32_glVertexAttrib4f(index, v[0], v[1], 0.0f, 1.0f);
}
void ios32_glVertexAttrib3fv(GLuint index, const GLfloat* v) {
    FORWARD_IF_GL(glVertexAttrib3fv(index, v));
    if (v) ios32_glVertexAttrib4f(index, v[0], v[1], v[2], 1.0f);
}

// There is no multisampling here to take a coverage from, so the value is
// only kept: a guest that sets it and reads it back gets what it set.
void ios32_glSampleCoverage(GLfloat value, GLboolean invert) {
    FORWARD_IF_GL(glSampleCoverage(value, invert));
    C().sample_coverage = std::min(std::max(value, 0.0f), 1.0f);
    C().sample_coverage_invert = invert != GL_FALSE;
}

void ios32_glReleaseShaderCompiler(void) {
    FORWARD_IF_GL(glReleaseShaderCompiler());
}

GLboolean ios32_glIsShader(GLuint shader) {
    FORWARD_IF_GL_R(glIsShader(shader));
    return S().shaders.count(shader) ? GL_TRUE : GL_FALSE;
}
GLboolean ios32_glIsBuffer(GLuint buffer) {
    FORWARD_IF_GL_R(glIsBuffer(buffer));
    return buffer && S().buffers.count(buffer) ? GL_TRUE : GL_FALSE;
}
GLboolean ios32_glIsFramebuffer(GLuint framebuffer) {
    FORWARD_IF_GL_R(glIsFramebuffer(framebuffer));
    return framebuffer && S().framebuffers.count(framebuffer) ? GL_TRUE : GL_FALSE;
}
GLboolean ios32_glIsRenderbuffer(GLuint renderbuffer) {
    FORWARD_IF_GL_R(glIsRenderbuffer(renderbuffer));
    return renderbuffer && S().renderbuffers.count(renderbuffer) ? GL_TRUE : GL_FALSE;
}

void ios32_glGetAttachedShaders(GLuint program, GLsizei maxCount, GLsizei* count, GLuint* shaders) {
    FORWARD_IF_GL(glGetAttachedShaders(program, maxCount, count, shaders));
    auto it = S().programs.find(program);
    if (it == S().programs.end()) { setError(GL_INVALID_VALUE); return; }
    GLsizei n = 0;
    for (GLuint sh : {it->second.vs, it->second.fs}) {
        if (!sh) continue;
        if (shaders && n < maxCount) shaders[n] = sh;
        if (n < maxCount) ++n;
    }
    if (count) *count = n;
}

void ios32_glGetTexParameterfv(GLenum target, GLenum pname, GLfloat* params) {
    FORWARD_IF_GL(glGetTexParameterfv(target, pname, params));
    if (!params) return;
    // The one texture parameter that is a fraction.
    if (pname == 0x84FE) {  // GL_TEXTURE_MAX_ANISOTROPY_EXT
        Tex* t = boundTexture(target);
        *params = t ? t->max_anisotropy : 0.0f;
        return;
    }
    GLint v = 0;
    ios32_glGetTexParameteriv(target, pname, &v);
    *params = (GLfloat)v;
}

// No binary shader format is offered -- GL_NUM_SHADER_BINARY_FORMATS is zero
// here as it is on every iOS driver -- so any format named is not one.
void ios32_glShaderBinary(GLsizei n, const GLuint* shaders, GLenum binaryformat,
                          const void* binary, GLsizei length) {
    FORWARD_IF_GL(glShaderBinary(n, shaders, binaryformat, binary, length));
    setError(GL_INVALID_ENUM);
}

// EXT_texture_storage, and ES 3.0's glTexStorage2D after it: every level of
// an immutable texture given its storage at once, from a sized format, which
// is a sequence of glTexImage2D calls with the unsized format and type that
// sized one stands for. A compressed format is its own sized one, and an
// engine that finds the extension in the list allocates its PVRTC textures
// this way and fills them with glCompressedTexSubImage2D: refused here, every
// one of them was black. Of a cube map it is all six faces.
//
// What is refused, and in which order, is as an iPhone 5 answered
// (tools/devprobe/cases/fw_gles_storage.m).
static bool unsizedFormat(GLenum sized, GLenum* format, GLenum* type) {
    switch (sized) {
        case GL_RGBA8_OES: *format = GL_RGBA; *type = GL_UNSIGNED_BYTE; return true;
        case GL_RGB8_OES: *format = GL_RGB; *type = GL_UNSIGNED_BYTE; return true;
        case GL_RGB565: *format = GL_RGB; *type = GL_UNSIGNED_SHORT_5_6_5; return true;
        case GL_RGBA4: *format = GL_RGBA; *type = GL_UNSIGNED_SHORT_4_4_4_4; return true;
        case GL_RGB5_A1: *format = GL_RGBA; *type = GL_UNSIGNED_SHORT_5_5_5_1; return true;
        case GL_ALPHA8_EXT: *format = GL_ALPHA; *type = GL_UNSIGNED_BYTE; return true;
        case GL_LUMINANCE8_EXT: *format = GL_LUMINANCE; *type = GL_UNSIGNED_BYTE; return true;
        case GL_LUMINANCE8_ALPHA8_EXT:
            *format = GL_LUMINANCE_ALPHA;
            *type = GL_UNSIGNED_BYTE;
            return true;
        case GL_BGRA8_EXT: *format = GL_BGRA_EXT; *type = GL_UNSIGNED_BYTE; return true;
        // EXT_texture_rg's, and the float ones OES_texture_float and
        // OES_texture_half_float add to EXT_texture_storage: each the format
        // and type glTexImage2D takes them as (see pixelLayout).
        case GL_R8_EXT: *format = GL_RED_EXT; *type = GL_UNSIGNED_BYTE; return true;
        case GL_SRGB8_ALPHA8_EXT: *format = GL_SRGB_ALPHA_EXT; *type = GL_UNSIGNED_BYTE; return true;
        case GL_RG8_EXT: *format = GL_RG_EXT; *type = GL_UNSIGNED_BYTE; return true;
        case GL_RGBA16F_EXT: *format = GL_RGBA; *type = GL_HALF_FLOAT_OES; return true;
        case GL_RGBA32F_EXT: *format = GL_RGBA; *type = GL_FLOAT; return true;
        case GL_ALPHA16F_EXT: *format = GL_ALPHA; *type = GL_HALF_FLOAT_OES; return true;
        case GL_ALPHA32F_EXT: *format = GL_ALPHA; *type = GL_FLOAT; return true;
        case GL_LUMINANCE16F_EXT: *format = GL_LUMINANCE; *type = GL_HALF_FLOAT_OES; return true;
        case GL_LUMINANCE32F_EXT: *format = GL_LUMINANCE; *type = GL_FLOAT; return true;
        case GL_LUMINANCE_ALPHA16F_EXT:
            *format = GL_LUMINANCE_ALPHA;
            *type = GL_HALF_FLOAT_OES;
            return true;
        case GL_LUMINANCE_ALPHA32F_EXT:
            *format = GL_LUMINANCE_ALPHA;
            *type = GL_FLOAT;
            return true;
        case GL_R16F_EXT: *format = GL_RED_EXT; *type = GL_HALF_FLOAT_OES; return true;
        case GL_RG16F_EXT: *format = GL_RG_EXT; *type = GL_HALF_FLOAT_OES; return true;
        case GL_R32F_EXT: *format = GL_RED_EXT; *type = GL_FLOAT; return true;
        case GL_RG32F_EXT: *format = GL_RG_EXT; *type = GL_FLOAT; return true;
        default: return false;
    }
}

static bool plainPvrtc(GLenum format) {
    return format >= GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG && format <= GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG;
}

// `any_size` is ES 3.0's: a texture whose sides are no powers of two may have
// smaller levels.
static void giveStorage(GLenum target, GLsizei levels, GLenum internalformat, GLsizei width,
                        GLsizei height, bool any_size) {
    const bool cube = target == GL_TEXTURE_CUBE_MAP;
    if (!cube && target != GL_TEXTURE_2D) { setError(GL_INVALID_ENUM); return; }
    GLenum format = GL_RGBA, type = GL_UNSIGNED_BYTE;
    const bool compressed = plainPvrtc(internalformat);
    if (!compressed && !unsizedFormat(internalformat, &format, &type)) {
        setError(GL_INVALID_ENUM);
        return;
    }
    if (levels < 1 || width < 1 || height < 1 || (cube && width != height)) {
        setError(GL_INVALID_VALUE);
        return;
    }
    if (!imageSizeAllowed(width, height)) return;
    const bool pow2 = (width & (width - 1)) == 0 && (height & (height - 1)) == 0;
    Tex* const t = boundTexture(target);
    if (!t || t == &C().default_tex[cube ? 1 : 0] || t->storage_levels || levels > mipLevels(width, height)) {
        setError(GL_INVALID_OPERATION);
        return;
    }
    if (levels > 1 && !pow2 && !any_size) { setError(GL_INVALID_VALUE); return; }
    // PVRTC that is not square, or no power of two a side, is given storage
    // and refused its data, there as here: none of it is ever PVRTC.
    const bool as_pvrtc = compressed && pow2 && width == height;
    const GLenum first = cube ? GL_TEXTURE_CUBE_MAP_POSITIVE_X : GL_TEXTURE_2D;
    for (GLsizei l = 0; l < levels; ++l) {
        const GLsizei w = std::max(1, width >> l), h = std::max(1, height >> l);
        for (GLenum face = 0; face < (cube ? 6u : 1u); ++face) {
            if (as_pvrtc)
                ios32_glCompressedTexImage2D(first + face, l, internalformat, w, h, 0,
                                             (GLsizei)ios32::pvrtcLevelBytes(internalformat, w, h), nullptr);
            else
                ios32_glTexImage2D(first + face, l, (GLint)format, w, h, 0, format, type, nullptr);
        }
    }
    if (t->tex) t->storage_levels = levels;
}

void ios32_glTexStorage2DEXT(GLenum target, GLsizei levels, GLenum internalformat, GLsizei width,
                             GLsizei height) {
    FORWARD_IF_GL(glTexStorage2DEXT(target, levels, internalformat, width, height));
    giveStorage(target, levels, internalformat, width, height, false);
}

void ios32_glTexStorage2D(GLenum target, GLsizei levels, GLenum internalformat, GLsizei width,
                          GLsizei height) {
    FORWARD_IF_GL(glTexStorage2D(target, levels, internalformat, width, height));
    giveStorage(target, levels, internalformat, width, height, true);
}

// EXT_debug_marker and EXT_debug_label: what a capture tool shows. There is
// none here, so a marker goes nowhere. A label is the guest's to read back
// (both of an iPhone's lists name the extension), so it is kept by the
// object's type and name and handed back as it was set; it was the empty one
// whatever was set.
void ios32_glPushGroupMarkerEXT(GLsizei length, const GLchar* marker) {
    FORWARD_IF_GL(glPushGroupMarkerEXT(length, marker));
}
void ios32_glPopGroupMarkerEXT(void) { FORWARD_IF_GL(glPopGroupMarkerEXT()); }
void ios32_glInsertEventMarkerEXT(GLsizei length, const GLchar* marker) {
    FORWARD_IF_GL(glInsertEventMarkerEXT(length, marker));
}

// The kinds of object EXT_debug_label labels.
static bool labelledKind(GLenum type) {
    switch (type) {
        case GL_TEXTURE: case GL_FRAMEBUFFER: case GL_RENDERBUFFER:
        case 0x9151:  // GL_BUFFER_OBJECT_EXT
        case 0x8B48:  // GL_SHADER_OBJECT_EXT
        case 0x8B40:  // GL_PROGRAM_OBJECT_EXT
        case 0x9154:  // GL_VERTEX_ARRAY_OBJECT_EXT
        case 0x9153:  // GL_QUERY_OBJECT_EXT
        case 0x8A4F:  // GL_PROGRAM_PIPELINE_OBJECT_EXT
        case 0x82E8: case 0x8E22:  // GL_SAMPLER, GL_TRANSFORM_FEEDBACK
        case 0x8A53:  // GL_SYNC_OBJECT_APPLE
            return true;
        default:
            return false;
    }
}

void ios32_glLabelObjectEXT(GLenum type, GLuint object, GLsizei length, const GLchar* label) {
    FORWARD_IF_GL(glLabelObjectEXT(type, object, length, label));
    if (!labelledKind(type)) { setError(GL_INVALID_ENUM); return; }
    if (length < 0 && label) { setError(GL_INVALID_VALUE); return; }
    const std::pair<GLenum, GLuint> key{type, object};
    // No label, or an empty one, takes the label away.
    if (!label || (length == 0 && !label[0])) {
        S().labels.erase(key);
        return;
    }
    S().labels[key] = length > 0 ? std::string(label, (size_t)length) : std::string(label);
}

void ios32_glGetObjectLabelEXT(GLenum type, GLuint object, GLsizei bufSize, GLsizei* length,
                               GLchar* label) {
    FORWARD_IF_GL(glGetObjectLabelEXT(type, object, bufSize, length, label));
    if (!labelledKind(type)) { setError(GL_INVALID_ENUM); return; }
    if (bufSize < 0) { setError(GL_INVALID_VALUE); return; }
    auto it = S().labels.find({type, object});
    const std::string none;
    const std::string& kept = it == S().labels.end() ? none : it->second;
    // As much as fits with its terminator; the length is of what was written,
    // or of the whole label where nothing was asked to be written.
    if (label && bufSize > 0) {
        const size_t n = std::min(kept.size(), (size_t)bufSize - 1);
        memcpy(label, kept.data(), n);
        label[n] = 0;
        if (length) *length = (GLsizei)n;
    } else if (length) {
        *length = (GLsizei)kept.size();
    }
}

// A uniform's value, read back out of the program's own storage: the
// location's element, its components, a mat3's columns taken out of their
// sixteen-byte padding. Samplers answer the unit they were set to.
static bool uniformValue(GLuint program, GLint location, float* out, int* n) {
    auto it = S().programs.find(program);
    if (it == S().programs.end() || !it->second.linked) { setError(GL_INVALID_OPERATION); return false; }
    Prog& p = it->second;
    if (location < 0 || location >= (GLint)p.locs.size()) { setError(GL_INVALID_OPERATION); return false; }
    const Loc& l = p.locs[location];
    const GlslUniform& u = p.t.uniforms[l.uniform];
    const uint32_t stride = u.array_len > 1 ? u.size / u.array_len : u.size;
    const uint32_t off = u.offset + stride * l.element;
    if (u.is_sampler) {
        // What glUniform1i stored is the unit, and it is kept by Metal slot
        // rather than in the uniform block, which has no bytes for a sampler:
        // read from the block, every sampler answered whatever the program's
        // first uniform held.
        const int slot = u.sampler_index + l.element;
        out[0] = slot >= 0 && slot < (int)p.sampler_unit.size() ? (float)p.sampler_unit[slot]
                                                                 : 0.0f;
        *n = 1;
        return true;
    }
    const int comps = u.components;
    auto at = [&](uint32_t byte) -> float {
        if (off + byte + 4 > p.udata.size()) return 0.0f;
        if (u.is_int) {
            int32_t v;
            memcpy(&v, p.udata.data() + off + byte, 4);
            return (float)v;
        }
        float v;
        memcpy(&v, p.udata.data() + off + byte, 4);
        return v;
    };
    if (u.is_matrix && comps == 9) {
        for (int c = 0; c < 3; ++c)
            for (int r = 0; r < 3; ++r) out[c * 3 + r] = at((uint32_t)(c * 16 + r * 4));
        *n = 9;
        return true;
    }
    for (int i = 0; i < comps && i < 16; ++i) out[i] = at((uint32_t)i * 4);
    *n = std::min(comps, 16);
    return true;
}

void ios32_glGetUniformfv(GLuint program, GLint location, GLfloat* params) {
    FORWARD_IF_GL(glGetUniformfv(program, location, params));
    float v[16];
    int n = 0;
    if (!params || !uniformValue(program, location, v, &n)) return;
    memcpy(params, v, (size_t)n * sizeof(float));
}
