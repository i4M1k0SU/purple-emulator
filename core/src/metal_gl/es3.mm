// Part of core/src/metal_gl.mm: OpenGL ES 3.0.
// ------------------------------------------------------------ OpenGL ES 3.0
//
// The thirty-two entry points the GL census found unanswered. What each arm
// does with them is not the same, and the difference
// is the point rather than an omission:
//
//   * The GL arm answers all thirty-two, because the driver does. A guest that
//     asked its EAGLContext for ES 3.0 got a real ES 3.0 context -- see
//     Ios32GLContext in gles_bridge.mm -- and every one of these is then the
//     framework function of the same name.
//
//   * The Metal arm is an ES 2.0 implementation and says so: an ES 3.0 context
//     is refused there, so a guest under Metal has taken its own ES 2.0 path
//     and never issues most of what is below. Four families are answered
//     anyway, because they are cheap here and because two of them are reachable
//     from ES 2.0 through the extensions ES 3.0 folded in -- vertex array
//     objects (GL_OES_vertex_array_object) and buffer mapping
//     (GL_EXT_map_buffer_range), both of which had wrong answers in
//     gles_bridge.mm until now. The rest decline, with a line in the log and an
//     error the guest can read.
//
// The declines are not silent no-ops on purpose. The standing example of what a
// wrong answer costs is a guest that read an error it had not caused, believed
// it, and stopped. An answer that is "no" and is *said* leaves the guest's own
// fallback path free to run, which for a guest that has both an ES 3.0 and an
// ES 2.0 renderer is the whole difference.

// Which spelling of the vertex-array and buffer-mapping calls the GL arm has.
// Both families arrived as extensions and were folded into ES 3.0 unchanged, so
// the choice is made by the context that is current rather than by the name the
// guest used: an ES 2.0 context answers only glBindVertexArrayOES and
// glMapBufferRangeEXT, an ES 3.0 context answers the core names.
//
// Asked of the context and not cached. Ios32GLContext's -API answers what the
// guest *asked for* rather than what was made, which looks like the wrong thing
// to read here and is not: the only request that is rewritten is ES 1.1, and it
// is rewritten to ES 2.0, so -API is below 3 exactly when the context is not
// ES 3.0 and 3 exactly when it is. That invariant belongs to
// Ios32GLContext::ios32MadeAPI; if a future version of it makes an ES 3.0
// context for something that did not ask for one, this has to change with it.
//
// Not cached against the context pointer, which was the first shape of this: a
// released context and a freshly allocated one land on the same address often
// enough that the cache answers for the wrong one, and in the differential
// harness -- a context per arm per case -- that is most of the run.
static bool es3Current() {
    EAGLContext* c = [EAGLContext currentContext];
    return c && c.API >= kEAGLRenderingAPIOpenGLES3;
}

// What the Metal arm answers for an ES 3.0 entry point it has no implementation
// of. GL_INVALID_OPERATION is what a context of a version that does not have
// the call raises, so a guest's own error handling meets what it would have met
// on a device without ES 3.0 -- which is a path it wrote and shipped.
static void notHere(const char* what) {
    once(what);
    setError(GL_INVALID_OPERATION);
}

// ---- vertex array objects

void ios32_glGenVertexArrays(GLsizei n, GLuint* arrays) {
    if (!S().active) {
        if (es3Current()) glGenVertexArrays(n, arrays);
        else glGenVertexArraysOES(n, arrays);
        return;
    }
    if (n < 0) { setError(GL_INVALID_VALUE); return; }
    for (GLsizei i = 0; i < n && arrays; ++i) {
        GLuint name = S().vertex_array_names.take();
        S().vertex_arrays[name] = Vao{};
        arrays[i] = name;
    }
}

void ios32_glBindVertexArray(GLuint array) {
    if (!S().active) {
        if (es3Current()) glBindVertexArray(array);
        else glBindVertexArrayOES(array);
        return;
    }
    State& s = S();
    if (array == C().bound_vao) return;
    if (array != 0 && s.vertex_arrays.find(array) == s.vertex_arrays.end()) {
        // ES 3.0 refuses a name glGenVertexArrays never handed out; the OES
        // extension is the same sentence.
        setError(GL_INVALID_OPERATION);
        return;
    }
    // The state that is leaving goes back where it came from, and the state
    // that is arriving takes its place. Object zero's home is `attribs` and
    // `element_buffer` themselves -- the draw path reads those and knows
    // nothing about any of this, which is what keeps a vertex array object
    // from being a second copy of a piece of GL state.
    Vao out;
    memcpy(out.attribs, C().attribs, sizeof out.attribs);
    out.element_buffer = C().element_buffer;
    if (C().bound_vao == 0) s.vertex_arrays[0] = out;
    else s.vertex_arrays[C().bound_vao] = out;

    const Vao& in = s.vertex_arrays[array];
    memcpy(C().attribs, in.attribs, sizeof C().attribs);
    C().element_buffer = in.element_buffer;
    C().bound_vao = array;
}

void ios32_glDeleteVertexArrays(GLsizei n, const GLuint* arrays) {
    if (!S().active) {
        if (es3Current()) glDeleteVertexArrays(n, arrays);
        else glDeleteVertexArraysOES(n, arrays);
        return;
    }
    if (n < 0) { setError(GL_INVALID_VALUE); return; }
    State& s = S();
    for (GLsizei i = 0; i < n && arrays; ++i) {
        GLuint name = arrays[i];
        if (name == 0) continue;
        // Deleting the bound one binds zero, which GL spells out and which
        // matters here because the attribute state would otherwise be the dead
        // object's and nothing would ever put it back.
        if (name == C().bound_vao) ios32_glBindVertexArray(0);
        if (s.vertex_arrays.erase(name)) s.vertex_array_names.give(name);
    }
}

GLboolean ios32_glIsVertexArray(GLuint array) {
    if (!S().active) {
        return es3Current() ? glIsVertexArray(array) : glIsVertexArrayOES(array);
    }
    return array && S().vertex_arrays.count(array) ? GL_TRUE : GL_FALSE;
}

// ---- buffer mapping
//
// A Metal buffer made with the default storage mode on every device this runs
// on is shared memory, so a mapping *is* [buf contents] + offset and there is
// nothing to copy either way. That makes this arm's answer the complete one
// rather than an approximation -- which is worth saying because the answer it
// replaces was a null pointer, on the argument that no 32-bit address could
// name host memory. That argument is about the guest's address space and is
// still true; it is answered one layer up, in gles_bridge.mm, where the guest
// gets a bounce buffer inside its own window. Both arms hand back a host
// pointer and the bridge does the same thing with either.

static Buf* boundBufferFor(GLenum target) {
    State& s = S();
    GLuint name = 0;
    switch (target) {
        case GL_ARRAY_BUFFER: name = C().array_buffer; break;
        case GL_ELEMENT_ARRAY_BUFFER: name = C().element_buffer; break;
        default: setError(GL_INVALID_ENUM); return nullptr;
    }
    if (!name) { setError(GL_INVALID_OPERATION); return nullptr; }
    auto it = s.buffers.find(name);
    if (it == s.buffers.end() || !it->second.buf) {
        setError(GL_INVALID_OPERATION);
        return nullptr;
    }
    return &it->second;
}

// The switches, asked of the backend that holds them. Nothing routed this
// either, so a guest asking whether it may write depth was told by a driver
// that is not the one its draws run under. The default is GL's own rule: a
// state whose integer is non-zero reads as GL_TRUE.
void ios32_glGetBooleanv(GLenum pname, GLboolean* params) {
    FORWARD_IF_GL(glGetBooleanv(pname, params));
    if (!params) return;
    State& s = S();
    switch (pname) {
        case GL_DEPTH_WRITEMASK:
            *params = C().depth_key.write ? GL_TRUE : GL_FALSE;
            break;
        case GL_COLOR_WRITEMASK:
            for (int i = 0; i < 4; ++i)
                params[i] = (C().color_mask & (1 << i)) ? GL_TRUE : GL_FALSE;
            break;
        case GL_DEPTH_TEST: *params = C().depth_key.test ? GL_TRUE : GL_FALSE; break;
        case GL_STENCIL_TEST:
            *params = C().depth_key.stencil ? GL_TRUE : GL_FALSE;
            break;
        case GL_BLEND: *params = C().blend.on ? GL_TRUE : GL_FALSE; break;
        case GL_CULL_FACE: *params = C().cull_on ? GL_TRUE : GL_FALSE; break;
        case GL_SCISSOR_TEST: *params = C().scissor_on ? GL_TRUE : GL_FALSE; break;
        // As many words as ios32_glGetIntegerv writes for one name at most
        // (the compressed formats of an ES 1.1 context; GL_VIEWPORT and
        // GL_SCISSOR_BOX are four): one word here had the other three written
        // over this function's frame.
        default: {
            GLint v[kMostIntegerWords] = {};
            ios32_glGetIntegerv(pname, v);
            *params = v[0] ? GL_TRUE : GL_FALSE;
            break;
        }
    }
}

// What a buffer is, asked of the backend that owns it. Nothing routed this
// before, so a guest that asked -- or this side asking on its behalf, which is
// what the whole-buffer map needs to know how much to map -- would have reached
// the real driver and been told about a buffer it has never seen.
void ios32_glGetBufferParameteriv(GLenum target, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetBufferParameteriv(target, pname, params));
    if (!params) return;
    Buf* b = boundBufferFor(target);
    if (!b) { setError(GL_INVALID_OPERATION); return; }
    switch (pname) {
        case GL_BUFFER_SIZE: *params = (GLint)b->size; break;
        case GL_BUFFER_USAGE: *params = (GLint)b->usage; break;
        case 0x88BC: *params = b->mapped ? GL_TRUE : GL_FALSE; break;  // GL_BUFFER_MAPPED
        // OES_mapbuffer's, which is the one access it maps with.
        case 0x88BB: *params = 0x88B9; break;  // GL_BUFFER_ACCESS_OES: GL_WRITE_ONLY_OES
        case 0x9120: *params = (GLint)b->map_offset; break;            // GL_BUFFER_MAP_OFFSET
        case 0x9121: *params = (GLint)b->map_length; break;            // GL_BUFFER_MAP_LENGTH
        case 0x911F: *params = (GLint)b->map_access; break;            // GL_BUFFER_ACCESS_FLAGS
        default: setError(GL_INVALID_ENUM); break;
    }
}

void* ios32_glMapBufferRange(GLenum target, GLintptr offset, GLsizeiptr length,
                             GLbitfield access) {
    if (!S().active) {
        return es3Current() ? glMapBufferRange(target, offset, length, access)
                            : glMapBufferRangeEXT(target, offset, length, access);
    }
    Buf* b = boundBufferFor(target);
    if (!b) return nullptr;
    if (offset < 0 || length <= 0 || (GLsizeiptr)(offset + length) > (GLsizeiptr)b->size) {
        setError(GL_INVALID_VALUE);
        return nullptr;
    }
    if (b->mapped) { setError(GL_INVALID_OPERATION); return nullptr; }
    if ((access & (GL_MAP_READ_BIT | GL_MAP_WRITE_BIT)) == 0) {
        setError(GL_INVALID_OPERATION);
        return nullptr;
    }
    b->mapped = true;
    b->map_offset = offset;
    b->map_length = length;
    b->map_access = access;
    return (uint8_t*)[b->buf contents] + offset;
}

GLboolean ios32_glUnmapBuffer(GLenum target) {
    if (!S().active) {
        return es3Current() ? glUnmapBuffer(target) : glUnmapBufferOES(target);
    }
    Buf* b = boundBufferFor(target);
    if (!b) return GL_FALSE;
    if (!b->mapped) { setError(GL_INVALID_OPERATION); return GL_FALSE; }
    b->mapped = false;
    // Shared storage: what the guest wrote is already in the buffer. GL_TRUE
    // is "the contents survived", and here they cannot fail to.
    return GL_TRUE;
}

void ios32_glFlushMappedBufferRange(GLenum target, GLintptr offset, GLsizeiptr length) {
    if (!S().active) {
        if (es3Current()) glFlushMappedBufferRange(target, offset, length);
        else glFlushMappedBufferRangeEXT(target, offset, length);
        return;
    }
    Buf* b = boundBufferFor(target);
    if (!b) return;
    if (!b->mapped || !(b->map_access & GL_MAP_FLUSH_EXPLICIT_BIT)) {
        setError(GL_INVALID_OPERATION);
        return;
    }
    if (offset < 0 || length < 0 || offset + length > b->map_length) {
        setError(GL_INVALID_VALUE);
        return;
    }
    // Nothing to do: the range the guest wrote and the range the GPU reads are
    // the same bytes.
}

// ---- the framebuffer calls that have one attachment to talk about
//
// This backend draws into exactly one colour attachment, so all three of these
// are validation and a record. That is not a shortcut: with GL_MAX_DRAW_BUFFERS
// at 1 and one colour attachment, GL says the only accepted arguments are the
// ones below, and answering the others with an error is what a conformant
// implementation of that size does.

void ios32_glReadBuffer(GLenum src) {
    FORWARD_IF_GL(glReadBuffer(src));
    State& s = S();
    const GLenum want = C().bound_fbo ? GL_COLOR_ATTACHMENT0 : GL_BACK;
    if (src == GL_NONE || src == want) return;
    if (src >= GL_COLOR_ATTACHMENT0 && src <= GL_COLOR_ATTACHMENT0 + 15) {
        notHere("only colour attachment 0 exists here; glReadBuffer refused the rest");
        return;
    }
    setError(GL_INVALID_ENUM);
}

void ios32_glDrawBuffers(GLsizei n, const GLenum* bufs) {
    FORWARD_IF_GL(glDrawBuffers(n, bufs));
    if (n < 0) { setError(GL_INVALID_VALUE); return; }
    if (n > 1) { notHere("GL_MAX_DRAW_BUFFERS is 1 here; glDrawBuffers refused more"); return; }
    if (n == 0 || !bufs) return;
    const GLenum want = C().bound_fbo ? GL_COLOR_ATTACHMENT0 : GL_BACK;
    if (bufs[0] == GL_NONE || bufs[0] == want) return;
    notHere("only colour attachment 0 exists here; glDrawBuffers refused the rest");
}

void ios32_glInvalidateFramebuffer(GLenum target, GLsizei numAttachments,
                                   const GLenum* attachments) {
    FORWARD_IF_GL(glInvalidateFramebuffer(target, numAttachments, attachments));
    if (target != GL_FRAMEBUFFER && target != GL_READ_FRAMEBUFFER &&
        target != GL_DRAW_FRAMEBUFFER) {
        setError(GL_INVALID_ENUM);
        return;
    }
    if (numAttachments < 0) { setError(GL_INVALID_VALUE); return; }
    // A promise that the named attachments will not be read again, and the
    // contents then become undefined. Leaving them alone is one of the values
    // "undefined" takes, and it is the one the ES 2.0 spelling of this already
    // takes here -- see _glDiscardFramebufferEXT in gles_bridge.mm. Where the
    // hint would pay is in a render pass's store action, and this backend
    // settles those when it builds the pass rather than from here.
    (void)attachments;
}

// ---- multisampled renderbuffers

void ios32_glRenderbufferStorageMultisample(GLenum target, GLsizei samples,
                                            GLenum internalformat, GLsizei width,
                                            GLsizei height) {
    // Forwarded rather than degraded on this arm, unlike the APPLE spelling in
    // gles_bridge.mm. The difference is the resolve: the APPLE extension
    // resolves with glResolveMultisampleFramebufferAPPLE, which nothing here
    // answers, so real multisampled storage would leave the guest's
    // single-sample texture empty. ES 3.0 resolves with glBlitFramebuffer,
    // which this arm forwards, so both halves are real.
    FORWARD_IF_GL(glRenderbufferStorageMultisample(target, samples, internalformat,
                                                   width, height));
    // And on the Metal arm, where there is no multisampling at all, storage is
    // taken at its single-sample face value -- which leaves the framebuffer
    // complete and costs the guest only the anti-aliasing. Same answer as the
    // APPLE spelling, and for the same reason.
    once("multisampled renderbuffers are given storage for one sample");
    ios32_glRenderbufferStorage(target, internalformat, width, height);
}

void ios32_glBlitFramebuffer(GLint srcX0, GLint srcY0, GLint srcX1, GLint srcY1,
                             GLint dstX0, GLint dstY0, GLint dstX1, GLint dstY1,
                             GLbitfield mask, GLenum filter) {
    FORWARD_IF_GL(glBlitFramebuffer(srcX0, srcY0, srcX1, srcY1, dstX0, dstY0, dstX1,
                                    dstY1, mask, filter));
    (void)mask;
    (void)filter;
    notHere("glBlitFramebuffer is not implemented on the Metal backend");
}

// ---- program binaries
//
// GL_NUM_PROGRAM_BINARY_FORMATS is zero on this backend, and these two are the
// answers the specification gives for that: no format is accepted, and there is
// no program whose binary can be retrieved. Truthful rather than declined --
// a guest that asks how many formats there are before it caches anything never
// reaches either of them.

void ios32_glProgramBinary(GLuint program, GLenum binaryFormat, const void* binary,
                           GLsizei length) {
    FORWARD_IF_GL(glProgramBinary(program, binaryFormat, binary, length));
    if (S().programs.find(program) == S().programs.end()) { setError(GL_INVALID_OPERATION); return; }
    setError(GL_INVALID_ENUM);
}

void ios32_glGetProgramBinary(GLuint program, GLsizei bufSize, GLsizei* length,
                              GLenum* binaryFormat, void* binary) {
    FORWARD_IF_GL(glGetProgramBinary(program, bufSize, length, binaryFormat, binary));
    (void)bufSize;
    (void)binaryFormat;
    (void)binary;
    if (length) *length = 0;
    setError(GL_INVALID_OPERATION);
}

// ---- uniform blocks
//
// The translator in glsl_msl.cpp reads GLSL ES 1.00, which has no uniform
// blocks, so a program linked on this arm has none -- and "none" is a state GL
// has answers for. GL_INVALID_INDEX for a name no block goes by, and
// GL_INVALID_VALUE for an index past GL_ACTIVE_UNIFORM_BLOCKS, are those
// answers rather than refusals.

GLuint ios32_glGetUniformBlockIndex(GLuint program, const GLchar* uniformBlockName) {
    FORWARD_IF_GL_R(glGetUniformBlockIndex(program, uniformBlockName));
    if (S().programs.find(program) == S().programs.end()) {
        setError(GL_INVALID_OPERATION);
        return GL_INVALID_INDEX;
    }
    return GL_INVALID_INDEX;
}

void ios32_glGetActiveUniformBlockiv(GLuint program, GLuint uniformBlockIndex, GLenum pname,
                                     GLint* params) {
    FORWARD_IF_GL(glGetActiveUniformBlockiv(program, uniformBlockIndex, pname, params));
    (void)pname;
    (void)params;
    setError(S().programs.count(program) ? GL_INVALID_VALUE : GL_INVALID_OPERATION);
}

void ios32_glGetActiveUniformBlockName(GLuint program, GLuint uniformBlockIndex,
                                       GLsizei bufSize, GLsizei* length,
                                       GLchar* uniformBlockName) {
    FORWARD_IF_GL(glGetActiveUniformBlockName(program, uniformBlockIndex, bufSize, length,
                                              uniformBlockName));
    if (length) *length = 0;
    if (uniformBlockName && bufSize > 0) uniformBlockName[0] = '\0';
    setError(S().programs.count(program) ? GL_INVALID_VALUE : GL_INVALID_OPERATION);
}

void ios32_glGetActiveUniformsiv(GLuint program, GLsizei uniformCount,
                                 const GLuint* uniformIndices, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetActiveUniformsiv(program, uniformCount, uniformIndices, pname, params));
    (void)uniformCount;
    (void)uniformIndices;
    (void)pname;
    (void)params;
    notHere("glGetActiveUniformsiv is not implemented on the Metal backend");
}

void ios32_glUniformBlockBinding(GLuint program, GLuint uniformBlockIndex,
                                 GLuint uniformBlockBinding) {
    FORWARD_IF_GL(glUniformBlockBinding(program, uniformBlockIndex, uniformBlockBinding));
    (void)uniformBlockIndex;
    (void)uniformBlockBinding;
    setError(S().programs.count(program) ? GL_INVALID_VALUE : GL_INVALID_OPERATION);
}

void ios32_glBindBufferBase(GLenum target, GLuint index, GLuint buffer) {
    FORWARD_IF_GL(glBindBufferBase(target, index, buffer));
    (void)index;
    (void)buffer;
    if (target != GL_UNIFORM_BUFFER && target != GL_TRANSFORM_FEEDBACK_BUFFER) {
        setError(GL_INVALID_ENUM);
        return;
    }
    notHere("indexed buffer bindings are not implemented on the Metal backend");
}

// ---- transform feedback and queries
//
// Both are whole subsystems rather than entry points, and both would be
// answered here by pretending: a transform feedback that captures nothing hands
// the guest a buffer of stale bytes it will draw, and a query that answers zero
// samples tells an occlusion test that everything is hidden. Declining says the
// same thing without drawing a picture out of it.

void ios32_glGenTransformFeedbacks(GLsizei n, GLuint* ids) {
    FORWARD_IF_GL(glGenTransformFeedbacks(n, ids));
    for (GLsizei i = 0; i < n && ids; ++i) ids[i] = 0;
    notHere("transform feedback is not implemented on the Metal backend");
}

void ios32_glBindTransformFeedback(GLenum target, GLuint id) {
    FORWARD_IF_GL(glBindTransformFeedback(target, id));
    (void)target;
    (void)id;
    notHere("transform feedback is not implemented on the Metal backend");
}

void ios32_glDeleteTransformFeedbacks(GLsizei n, const GLuint* ids) {
    FORWARD_IF_GL(glDeleteTransformFeedbacks(n, ids));
    (void)n;
    (void)ids;
    // Deleting names that were never handed out raises nothing in GL, and this
    // arm handed out none.
}

void ios32_glBeginTransformFeedback(GLenum primitiveMode) {
    FORWARD_IF_GL(glBeginTransformFeedback(primitiveMode));
    (void)primitiveMode;
    notHere("transform feedback is not implemented on the Metal backend");
}

void ios32_glEndTransformFeedback(void) {
    FORWARD_IF_GL(glEndTransformFeedback());
    notHere("transform feedback is not implemented on the Metal backend");
}

void ios32_glTransformFeedbackVaryings(GLuint program, GLsizei count,
                                       const GLchar* const* varyings, GLenum bufferMode) {
    FORWARD_IF_GL(glTransformFeedbackVaryings(program, count, varyings, bufferMode));
    (void)count;
    (void)varyings;
    (void)bufferMode;
    if (!S().programs.count(program)) { setError(GL_INVALID_VALUE); return; }
    notHere("transform feedback is not implemented on the Metal backend");
}

void ios32_glGenQueries(GLsizei n, GLuint* ids) {
    FORWARD_IF_GL(glGenQueries(n, ids));
    for (GLsizei i = 0; i < n && ids; ++i) ids[i] = 0;
    notHere("occlusion queries are not implemented on the Metal backend");
}

void ios32_glDeleteQueries(GLsizei n, const GLuint* ids) {
    FORWARD_IF_GL(glDeleteQueries(n, ids));
    (void)n;
    (void)ids;
}

void ios32_glBeginQuery(GLenum target, GLuint id) {
    FORWARD_IF_GL(glBeginQuery(target, id));
    (void)target;
    (void)id;
    notHere("occlusion queries are not implemented on the Metal backend");
}

void ios32_glEndQuery(GLenum target) {
    FORWARD_IF_GL(glEndQuery(target));
    (void)target;
    notHere("occlusion queries are not implemented on the Metal backend");
}

void ios32_glGetQueryObjectuiv(GLuint id, GLenum pname, GLuint* params) {
    FORWARD_IF_GL(glGetQueryObjectuiv(id, pname, params));
    (void)id;
    // GL_QUERY_RESULT_AVAILABLE is the one a guest polls, and answering it
    // "not yet" forever is a hang. The name was never handed out, so the
    // specified answer is an error and nothing written.
    (void)pname;
    (void)params;
    setError(GL_INVALID_OPERATION);
}

// ---- the rest

void ios32_glTexImage3D(GLenum target, GLint level, GLint internalformat, GLsizei width,
                        GLsizei height, GLsizei depth, GLint border, GLenum format,
                        GLenum type, const void* pixels) {
    FORWARD_IF_GL(glTexImage3D(target, level, internalformat, width, height, depth, border,
                               format, type, pixels));
    (void)level; (void)internalformat; (void)width; (void)height; (void)depth;
    (void)border; (void)format; (void)type; (void)pixels;
    if (target != GL_TEXTURE_3D && target != GL_TEXTURE_2D_ARRAY) {
        setError(GL_INVALID_ENUM);
        return;
    }
    notHere("3D textures are not implemented on the Metal backend");
}

void ios32_glVertexAttribIPointer(GLuint index, GLint size, GLenum type, GLsizei stride,
                                  const void* pointer) {
    FORWARD_IF_GL(glVertexAttribIPointer(index, size, type, stride, pointer));
    (void)size; (void)type; (void)stride; (void)pointer;
    if (index >= 16) { setError(GL_INVALID_VALUE); return; }
    // Every attribute is widened to float on the way in here -- see the note at
    // the top of this file about vertex formats -- and an integer attribute is
    // the one case where that is not a widening but a change of meaning. It can
    // only be read by a shader that declares it `in int`, which is GLSL ES 3.00,
    // which this arm does not translate. So the array is left unset rather than
    // set to something a float attribute would then read.
    notHere("integer vertex attributes are not implemented on the Metal backend");
}


// ---- the rest of what the corpus calls
//
// One family at a time, the same way as above: what this arm has an answer for
// is answered, what the specification gives a definite "no" for is given it,
// and the rest is declined out loud. None of it is reached through an ES 3.0
// context here -- -initWithAPI: refuses one under Metal -- so a guest that
// gets this far is one calling ES 3.0 on an ES 2.0 context, and on a device
// GL_INVALID_OPERATION is what it would have been told.
//
// The separate-shader-object and APPLE entry points are ES 2.0 extensions, and
// this arm does not list either in GL_EXTENSIONS; a guest that calls them
// without asking is told the same thing.

// The ES 3.0 forms of the separate-shader-object extension, which only the ES
// 3.0 header declares and which the driver exports all the same.
GL_API GLvoid glProgramUniform1uiEXT(GLuint program, GLint location, GLuint x);
GL_API GLvoid glProgramUniform2uiEXT(GLuint program, GLint location, GLuint x, GLuint y);
GL_API GLvoid glProgramUniform3uiEXT(GLuint program, GLint location, GLuint x, GLuint y,
                                     GLuint z);
GL_API GLvoid glProgramUniform4uiEXT(GLuint program, GLint location, GLuint x, GLuint y,
                                     GLuint z, GLuint w);
GL_API GLvoid glProgramUniform1uivEXT(GLuint program, GLint location, GLsizei count,
                                      const GLuint* value);
GL_API GLvoid glProgramUniform2uivEXT(GLuint program, GLint location, GLsizei count,
                                      const GLuint* value);
GL_API GLvoid glProgramUniform3uivEXT(GLuint program, GLint location, GLsizei count,
                                      const GLuint* value);
GL_API GLvoid glProgramUniform4uivEXT(GLuint program, GLint location, GLsizei count,
                                      const GLuint* value);
GL_API GLvoid glProgramUniformMatrix2x3fvEXT(GLuint program, GLint location,
                                             GLsizei count, GLboolean transpose,
                                             const GLfloat* value);
GL_API GLvoid glProgramUniformMatrix2x4fvEXT(GLuint program, GLint location,
                                             GLsizei count, GLboolean transpose,
                                             const GLfloat* value);
GL_API GLvoid glProgramUniformMatrix3x2fvEXT(GLuint program, GLint location,
                                             GLsizei count, GLboolean transpose,
                                             const GLfloat* value);
GL_API GLvoid glProgramUniformMatrix3x4fvEXT(GLuint program, GLint location,
                                             GLsizei count, GLboolean transpose,
                                             const GLfloat* value);
GL_API GLvoid glProgramUniformMatrix4x2fvEXT(GLuint program, GLint location,
                                             GLsizei count, GLboolean transpose,
                                             const GLfloat* value);
GL_API GLvoid glProgramUniformMatrix4x3fvEXT(GLuint program, GLint location,
                                             GLsizei count, GLboolean transpose,
                                             const GLfloat* value);

const GLubyte* ios32_glGetStringi(GLenum name, GLuint index) {
    FORWARD_IF_GL_R(glGetStringi(name, index));
    (void)name; (void)index;
    notHere("glGetStringi is not implemented on the Metal backend");
    return nullptr;
}

void ios32_glTexSubImage3D(GLenum target, GLint level, GLint xoffset, GLint yoffset,
                           GLint zoffset, GLsizei width, GLsizei height, GLsizei depth,
                           GLenum format, GLenum type, const void* pixels) {
    FORWARD_IF_GL(glTexSubImage3D(target, level, xoffset, yoffset, zoffset, width, height,
                                  depth, format, type, pixels));
    (void)target; (void)level; (void)xoffset; (void)yoffset; (void)zoffset; (void)width;
    (void)height; (void)depth; (void)format; (void)type; (void)pixels;
    notHere("3D textures are not implemented on the Metal backend");
}

void ios32_glCompressedTexImage3D(GLenum target, GLint level, GLenum internalformat,
                                  GLsizei width, GLsizei height, GLsizei depth,
                                  GLint border, GLsizei imageSize, const void* data) {
    FORWARD_IF_GL(glCompressedTexImage3D(target, level, internalformat, width, height,
                                         depth, border, imageSize, data));
    (void)target; (void)level; (void)internalformat; (void)width; (void)height;
    (void)depth; (void)border; (void)imageSize; (void)data;
    notHere("3D textures are not implemented on the Metal backend");
}

void ios32_glCompressedTexSubImage3D(GLenum target, GLint level, GLint xoffset,
                                     GLint yoffset, GLint zoffset, GLsizei width,
                                     GLsizei height, GLsizei depth, GLenum format,
                                     GLsizei imageSize, const void* data) {
    FORWARD_IF_GL(glCompressedTexSubImage3D(target, level, xoffset, yoffset, zoffset,
                                            width, height, depth, format, imageSize,
                                            data));
    (void)target; (void)level; (void)xoffset; (void)yoffset; (void)zoffset; (void)width;
    (void)height; (void)depth; (void)format; (void)imageSize; (void)data;
    notHere("3D textures are not implemented on the Metal backend");
}

void ios32_glTexStorage3D(GLenum target, GLsizei levels, GLenum internalformat,
                          GLsizei width, GLsizei height, GLsizei depth) {
    FORWARD_IF_GL(glTexStorage3D(target, levels, internalformat, width, height, depth));
    (void)target; (void)levels; (void)internalformat; (void)width; (void)height;
    (void)depth;
    notHere("3D textures are not implemented on the Metal backend");
}

void ios32_glCopyTexSubImage3D(GLenum target, GLint level, GLint xoffset, GLint yoffset,
                               GLint zoffset, GLint x, GLint y, GLsizei width,
                               GLsizei height) {
    FORWARD_IF_GL(glCopyTexSubImage3D(target, level, xoffset, yoffset, zoffset, x, y,
                                      width, height));
    (void)target; (void)level; (void)xoffset; (void)yoffset; (void)zoffset; (void)x;
    (void)y; (void)width; (void)height;
    notHere("3D textures are not implemented on the Metal backend");
}

void ios32_glFramebufferTextureLayer(GLenum target, GLenum attachment, GLuint texture,
                                     GLint level, GLint layer) {
    FORWARD_IF_GL(glFramebufferTextureLayer(target, attachment, texture, level, layer));
    (void)target; (void)attachment; (void)texture; (void)level; (void)layer;
    notHere("3D textures are not implemented on the Metal backend");
}

void ios32_glBindBufferRange(GLenum target, GLuint index, GLuint buffer, GLintptr offset,
                             GLsizeiptr size) {
    FORWARD_IF_GL(glBindBufferRange(target, index, buffer, offset, size));
    (void)target; (void)index; (void)buffer; (void)offset; (void)size;
    notHere("indexed buffer bindings are not implemented on the Metal backend");
}

void ios32_glGetIntegeri_v(GLenum target, GLuint index, GLint* data) {
    FORWARD_IF_GL(glGetIntegeri_v(target, index, data));
    (void)target; (void)index; (void)data;
    notHere("indexed buffer bindings are not implemented on the Metal backend");
}

void ios32_glGetInteger64i_v(GLenum target, GLuint index, GLint64* data) {
    FORWARD_IF_GL(glGetInteger64i_v(target, index, data));
    (void)target; (void)index; (void)data;
    notHere("indexed buffer bindings are not implemented on the Metal backend");
}

void ios32_glGetTransformFeedbackVarying(GLuint program, GLuint index, GLsizei bufSize,
                                         GLsizei* length, GLsizei* size, GLenum* type,
                                         GLchar* name) {
    FORWARD_IF_GL(
        glGetTransformFeedbackVarying(program, index, bufSize, length, size, type, name));
    (void)program; (void)index; (void)bufSize; (void)length; (void)size; (void)type;
    (void)name;
    notHere("transform feedback is not implemented on the Metal backend");
}

void ios32_glPauseTransformFeedback(void) {
    FORWARD_IF_GL(glPauseTransformFeedback());
    notHere("transform feedback is not implemented on the Metal backend");
}

void ios32_glResumeTransformFeedback(void) {
    FORWARD_IF_GL(glResumeTransformFeedback());
    notHere("transform feedback is not implemented on the Metal backend");
}

GLboolean ios32_glIsTransformFeedback(GLuint id) {
    FORWARD_IF_GL_R(glIsTransformFeedback(id));
    (void)id;
    return GL_FALSE;
}

void ios32_glProgramParameteri(GLuint program, GLenum pname, GLint value) {
    FORWARD_IF_GL(glProgramParameteri(program, pname, value));
    (void)program; (void)value;
    // A hint, and the only one ES 3.0 defines. There are no program binary
    // formats on this arm, so there is nothing for it to change -- but the
    // call itself is valid and is accepted.
    if (pname != GL_PROGRAM_BINARY_RETRIEVABLE_HINT)
        setError(GL_INVALID_ENUM);
}

void ios32_glGenSamplers(GLsizei count, GLuint* samplers) {
    FORWARD_IF_GL(glGenSamplers(count, samplers));
    (void)count; (void)samplers;
    notHere("sampler objects are not implemented on the Metal backend");
}

void ios32_glDeleteSamplers(GLsizei count, const GLuint* samplers) {
    FORWARD_IF_GL(glDeleteSamplers(count, samplers));
    (void)count; (void)samplers;
    notHere("sampler objects are not implemented on the Metal backend");
}

void ios32_glBindSampler(GLuint unit, GLuint sampler) {
    FORWARD_IF_GL(glBindSampler(unit, sampler));
    (void)unit; (void)sampler;
    notHere("sampler objects are not implemented on the Metal backend");
}

GLboolean ios32_glIsSampler(GLuint sampler) {
    FORWARD_IF_GL_R(glIsSampler(sampler));
    (void)sampler;
    return GL_FALSE;
}

void ios32_glSamplerParameteri(GLuint sampler, GLenum pname, GLint param) {
    FORWARD_IF_GL(glSamplerParameteri(sampler, pname, param));
    (void)sampler; (void)pname; (void)param;
    notHere("sampler objects are not implemented on the Metal backend");
}

void ios32_glSamplerParameteriv(GLuint sampler, GLenum pname, const GLint* param) {
    FORWARD_IF_GL(glSamplerParameteriv(sampler, pname, param));
    (void)sampler; (void)pname; (void)param;
    notHere("sampler objects are not implemented on the Metal backend");
}

void ios32_glSamplerParameterf(GLuint sampler, GLenum pname, GLfloat param) {
    FORWARD_IF_GL(glSamplerParameterf(sampler, pname, param));
    (void)sampler; (void)pname; (void)param;
    notHere("sampler objects are not implemented on the Metal backend");
}

void ios32_glSamplerParameterfv(GLuint sampler, GLenum pname, const GLfloat* param) {
    FORWARD_IF_GL(glSamplerParameterfv(sampler, pname, param));
    (void)sampler; (void)pname; (void)param;
    notHere("sampler objects are not implemented on the Metal backend");
}

void ios32_glGetSamplerParameteriv(GLuint sampler, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetSamplerParameteriv(sampler, pname, params));
    (void)sampler; (void)pname; (void)params;
    notHere("sampler objects are not implemented on the Metal backend");
}

void ios32_glGetSamplerParameterfv(GLuint sampler, GLenum pname, GLfloat* params) {
    FORWARD_IF_GL(glGetSamplerParameterfv(sampler, pname, params));
    (void)sampler; (void)pname; (void)params;
    notHere("sampler objects are not implemented on the Metal backend");
}

void ios32_glClearBufferiv(GLenum buffer, GLint drawbuffer, const GLint* value) {
    FORWARD_IF_GL(glClearBufferiv(buffer, drawbuffer, value));
    (void)buffer; (void)drawbuffer; (void)value;
    notHere("glClearBuffer is not implemented on the Metal backend");
}

void ios32_glClearBufferuiv(GLenum buffer, GLint drawbuffer, const GLuint* value) {
    FORWARD_IF_GL(glClearBufferuiv(buffer, drawbuffer, value));
    (void)buffer; (void)drawbuffer; (void)value;
    notHere("glClearBuffer is not implemented on the Metal backend");
}

void ios32_glClearBufferfv(GLenum buffer, GLint drawbuffer, const GLfloat* value) {
    FORWARD_IF_GL(glClearBufferfv(buffer, drawbuffer, value));
    (void)buffer; (void)drawbuffer; (void)value;
    notHere("glClearBuffer is not implemented on the Metal backend");
}

void ios32_glClearBufferfi(GLenum buffer, GLint drawbuffer, GLfloat depth,
                           GLint stencil) {
    FORWARD_IF_GL(glClearBufferfi(buffer, drawbuffer, depth, stencil));
    (void)buffer; (void)drawbuffer; (void)depth; (void)stencil;
    notHere("glClearBuffer is not implemented on the Metal backend");
}

void ios32_glCopyBufferSubData(GLenum readTarget, GLenum writeTarget, GLintptr readOffset,
                               GLintptr writeOffset, GLsizeiptr size) {
    FORWARD_IF_GL(
        glCopyBufferSubData(readTarget, writeTarget, readOffset, writeOffset, size));
    (void)readTarget; (void)writeTarget; (void)readOffset; (void)writeOffset; (void)size;
    notHere("glCopyBufferSubData is not implemented on the Metal backend");
}

void ios32_glGetBufferParameteri64v(GLenum target, GLenum pname, GLint64* params) {
    FORWARD_IF_GL(glGetBufferParameteri64v(target, pname, params));
    // The 32-bit query widened. Nothing a buffer here has is larger than a
    // GLint holds.
    GLint v = 0;
    ios32_glGetBufferParameteriv(target, pname, &v);
    if (params)
        *params = v;
}

GLint ios32_glGetFragDataLocation(GLuint program, const GLchar* name) {
    FORWARD_IF_GL_R(glGetFragDataLocation(program, name));
    (void)program; (void)name;
    // GLSL ES 1.00, which is all this arm links, has no user-defined fragment
    // outputs, and -1 is what the specification answers for a name that is not
    // one.
    return -1;
}

void ios32_glGetInternalformativ(GLenum target, GLenum internalformat, GLenum pname,
                                 GLsizei bufSize, GLint* params) {
    FORWARD_IF_GL(glGetInternalformativ(target, internalformat, pname, bufSize, params));
    (void)target; (void)internalformat; (void)pname; (void)bufSize; (void)params;
    notHere("glGetInternalformativ is not implemented on the Metal backend");
}

void ios32_glGetUniformIndices(GLuint program, GLsizei uniformCount,
                               const GLchar* const* uniformNames,
                               GLuint* uniformIndices) {
    FORWARD_IF_GL(
        glGetUniformIndices(program, uniformCount, uniformNames, uniformIndices));
    (void)program; (void)uniformCount; (void)uniformNames; (void)uniformIndices;
    notHere("glGetUniformIndices is not implemented on the Metal backend");
}

void ios32_glGetUniformuiv(GLuint program, GLint location, GLuint* params) {
    FORWARD_IF_GL(glGetUniformuiv(program, location, params));
    (void)program; (void)location; (void)params;
    notHere("unsigned uniforms are not implemented on the Metal backend");
}

void ios32_glGetVertexAttribIiv(GLuint index, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetVertexAttribIiv(index, pname, params));
    (void)index; (void)pname; (void)params;
    notHere("integer vertex attributes are not implemented on the Metal backend");
}

void ios32_glGetVertexAttribIuiv(GLuint index, GLenum pname, GLuint* params) {
    FORWARD_IF_GL(glGetVertexAttribIuiv(index, pname, params));
    (void)index; (void)pname; (void)params;
    notHere("integer vertex attributes are not implemented on the Metal backend");
}

void ios32_glVertexAttribI4i(GLuint index, GLint x, GLint y, GLint z, GLint w) {
    FORWARD_IF_GL(glVertexAttribI4i(index, x, y, z, w));
    (void)index; (void)x; (void)y; (void)z; (void)w;
    notHere("integer vertex attributes are not implemented on the Metal backend");
}

void ios32_glVertexAttribI4iv(GLuint index, const GLint* v) {
    FORWARD_IF_GL(glVertexAttribI4iv(index, v));
    (void)index; (void)v;
    notHere("integer vertex attributes are not implemented on the Metal backend");
}

void ios32_glVertexAttribI4ui(GLuint index, GLuint x, GLuint y, GLuint z, GLuint w) {
    FORWARD_IF_GL(glVertexAttribI4ui(index, x, y, z, w));
    (void)index; (void)x; (void)y; (void)z; (void)w;
    notHere("integer vertex attributes are not implemented on the Metal backend");
}

void ios32_glVertexAttribI4uiv(GLuint index, const GLuint* v) {
    FORWARD_IF_GL(glVertexAttribI4uiv(index, v));
    (void)index; (void)v;
    notHere("integer vertex attributes are not implemented on the Metal backend");
}

void ios32_glInvalidateSubFramebuffer(GLenum target, GLsizei numAttachments,
                                      const GLenum* attachments, GLint x, GLint y,
                                      GLsizei width, GLsizei height) {
    FORWARD_IF_GL(glInvalidateSubFramebuffer(target, numAttachments, attachments, x, y,
                                             width, height));
    (void)target; (void)numAttachments; (void)attachments; (void)x; (void)y; (void)width;
    (void)height;
    // Invalidation says the contents may be thrown away, not that they must
    // be; keeping them is a conforming answer, and the only one a region of an
    // attachment can be given here, where a load action covers all of it.
}

void ios32_glUniform1ui(GLint location, GLuint v0) {
    FORWARD_IF_GL(glUniform1ui(location, v0));
    (void)v0;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniform2ui(GLint location, GLuint v0, GLuint v1) {
    FORWARD_IF_GL(glUniform2ui(location, v0, v1));
    (void)v0; (void)v1;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniform3ui(GLint location, GLuint v0, GLuint v1, GLuint v2) {
    FORWARD_IF_GL(glUniform3ui(location, v0, v1, v2));
    (void)v0; (void)v1; (void)v2;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniform4ui(GLint location, GLuint v0, GLuint v1, GLuint v2, GLuint v3) {
    FORWARD_IF_GL(glUniform4ui(location, v0, v1, v2, v3));
    (void)v0; (void)v1; (void)v2; (void)v3;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniform1uiv(GLint location, GLsizei count, const GLuint* value) {
    FORWARD_IF_GL(glUniform1uiv(location, count, value));
    (void)count; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniform2uiv(GLint location, GLsizei count, const GLuint* value) {
    FORWARD_IF_GL(glUniform2uiv(location, count, value));
    (void)count; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniform3uiv(GLint location, GLsizei count, const GLuint* value) {
    FORWARD_IF_GL(glUniform3uiv(location, count, value));
    (void)count; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniform4uiv(GLint location, GLsizei count, const GLuint* value) {
    FORWARD_IF_GL(glUniform4uiv(location, count, value));
    (void)count; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniformMatrix2x3fv(GLint location, GLsizei count, GLboolean transpose,
                                const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix2x3fv(location, count, transpose, value));
    (void)count; (void)transpose; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniformMatrix2x4fv(GLint location, GLsizei count, GLboolean transpose,
                                const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix2x4fv(location, count, transpose, value));
    (void)count; (void)transpose; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniformMatrix3x2fv(GLint location, GLsizei count, GLboolean transpose,
                                const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix3x2fv(location, count, transpose, value));
    (void)count; (void)transpose; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniformMatrix3x4fv(GLint location, GLsizei count, GLboolean transpose,
                                const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix3x4fv(location, count, transpose, value));
    (void)count; (void)transpose; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniformMatrix4x2fv(GLint location, GLsizei count, GLboolean transpose,
                                const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix4x2fv(location, count, transpose, value));
    (void)count; (void)transpose; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glUniformMatrix4x3fv(GLint location, GLsizei count, GLboolean transpose,
                                const GLfloat* value) {
    FORWARD_IF_GL(glUniformMatrix4x3fv(location, count, transpose, value));
    (void)count; (void)transpose; (void)value;
    if (location == -1)
        return;
    setError(GL_INVALID_OPERATION);
}

void ios32_glProgramParameteriEXT(GLuint program, GLenum pname, GLint value) {
    FORWARD_IF_GL(glProgramParameteriEXT(program, pname, value));
    (void)program; (void)value;
    // The same hint as the core spelling, and the extension's own parameter,
    // which asks for the separate-shader-object path this arm does not have.
    if (pname == GL_PROGRAM_SEPARABLE_EXT)
        notHere("separate shader objects are not implemented on the Metal backend");
    else if (pname != GL_PROGRAM_BINARY_RETRIEVABLE_HINT)
        setError(GL_INVALID_ENUM);
}

void ios32_glGenProgramPipelinesEXT(GLsizei n, GLuint* pipelines) {
    FORWARD_IF_GL(glGenProgramPipelinesEXT(n, pipelines));
    (void)n; (void)pipelines;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glDeleteProgramPipelinesEXT(GLsizei n, const GLuint* pipelines) {
    FORWARD_IF_GL(glDeleteProgramPipelinesEXT(n, pipelines));
    (void)n; (void)pipelines;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glBindProgramPipelineEXT(GLuint pipeline) {
    FORWARD_IF_GL(glBindProgramPipelineEXT(pipeline));
    (void)pipeline;
    notHere("separate shader objects are not implemented on the Metal backend");
}

GLboolean ios32_glIsProgramPipelineEXT(GLuint pipeline) {
    FORWARD_IF_GL_R(glIsProgramPipelineEXT(pipeline));
    (void)pipeline;
    return GL_FALSE;
}

void ios32_glUseProgramStagesEXT(GLuint pipeline, GLbitfield stages, GLuint program) {
    FORWARD_IF_GL(glUseProgramStagesEXT(pipeline, stages, program));
    (void)pipeline; (void)stages; (void)program;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glActiveShaderProgramEXT(GLuint pipeline, GLuint program) {
    FORWARD_IF_GL(glActiveShaderProgramEXT(pipeline, program));
    (void)pipeline; (void)program;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glValidateProgramPipelineEXT(GLuint pipeline) {
    FORWARD_IF_GL(glValidateProgramPipelineEXT(pipeline));
    (void)pipeline;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glGetProgramPipelineivEXT(GLuint pipeline, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetProgramPipelineivEXT(pipeline, pname, params));
    (void)pipeline; (void)pname; (void)params;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glGetProgramPipelineInfoLogEXT(GLuint pipeline, GLsizei bufSize,
                                          GLsizei* length, GLchar* infoLog) {
    FORWARD_IF_GL(glGetProgramPipelineInfoLogEXT(pipeline, bufSize, length, infoLog));
    (void)pipeline; (void)bufSize; (void)length; (void)infoLog;
    notHere("separate shader objects are not implemented on the Metal backend");
}

GLuint ios32_glCreateShaderProgramvEXT(GLenum type, GLsizei count,
                                       const GLchar* const* strings) {
    FORWARD_IF_GL_R(glCreateShaderProgramvEXT(type, count, strings));
    (void)type; (void)count; (void)strings;
    notHere("separate shader objects are not implemented on the Metal backend");
    return 0;
}

void ios32_glProgramUniform1fEXT(GLuint program, GLint location, GLfloat x) {
    FORWARD_IF_GL(glProgramUniform1fEXT(program, location, x));
    (void)program; (void)location; (void)x;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform2fEXT(GLuint program, GLint location, GLfloat x, GLfloat y) {
    FORWARD_IF_GL(glProgramUniform2fEXT(program, location, x, y));
    (void)program; (void)location; (void)x; (void)y;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform3fEXT(GLuint program, GLint location, GLfloat x, GLfloat y,
                                 GLfloat z) {
    FORWARD_IF_GL(glProgramUniform3fEXT(program, location, x, y, z));
    (void)program; (void)location; (void)x; (void)y; (void)z;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform4fEXT(GLuint program, GLint location, GLfloat x, GLfloat y,
                                 GLfloat z, GLfloat w) {
    FORWARD_IF_GL(glProgramUniform4fEXT(program, location, x, y, z, w));
    (void)program; (void)location; (void)x; (void)y; (void)z; (void)w;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform1iEXT(GLuint program, GLint location, GLint x) {
    FORWARD_IF_GL(glProgramUniform1iEXT(program, location, x));
    (void)program; (void)location; (void)x;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform2iEXT(GLuint program, GLint location, GLint x, GLint y) {
    FORWARD_IF_GL(glProgramUniform2iEXT(program, location, x, y));
    (void)program; (void)location; (void)x; (void)y;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform3iEXT(GLuint program, GLint location, GLint x, GLint y,
                                 GLint z) {
    FORWARD_IF_GL(glProgramUniform3iEXT(program, location, x, y, z));
    (void)program; (void)location; (void)x; (void)y; (void)z;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform4iEXT(GLuint program, GLint location, GLint x, GLint y,
                                 GLint z, GLint w) {
    FORWARD_IF_GL(glProgramUniform4iEXT(program, location, x, y, z, w));
    (void)program; (void)location; (void)x; (void)y; (void)z; (void)w;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform1uiEXT(GLuint program, GLint location, GLuint x) {
    FORWARD_IF_GL(glProgramUniform1uiEXT(program, location, x));
    (void)program; (void)location; (void)x;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform2uiEXT(GLuint program, GLint location, GLuint x, GLuint y) {
    FORWARD_IF_GL(glProgramUniform2uiEXT(program, location, x, y));
    (void)program; (void)location; (void)x; (void)y;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform3uiEXT(GLuint program, GLint location, GLuint x, GLuint y,
                                  GLuint z) {
    FORWARD_IF_GL(glProgramUniform3uiEXT(program, location, x, y, z));
    (void)program; (void)location; (void)x; (void)y; (void)z;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform4uiEXT(GLuint program, GLint location, GLuint x, GLuint y,
                                  GLuint z, GLuint w) {
    FORWARD_IF_GL(glProgramUniform4uiEXT(program, location, x, y, z, w));
    (void)program; (void)location; (void)x; (void)y; (void)z; (void)w;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform1fvEXT(GLuint program, GLint location, GLsizei count,
                                  const GLfloat* value) {
    FORWARD_IF_GL(glProgramUniform1fvEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform2fvEXT(GLuint program, GLint location, GLsizei count,
                                  const GLfloat* value) {
    FORWARD_IF_GL(glProgramUniform2fvEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform3fvEXT(GLuint program, GLint location, GLsizei count,
                                  const GLfloat* value) {
    FORWARD_IF_GL(glProgramUniform3fvEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform4fvEXT(GLuint program, GLint location, GLsizei count,
                                  const GLfloat* value) {
    FORWARD_IF_GL(glProgramUniform4fvEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform1ivEXT(GLuint program, GLint location, GLsizei count,
                                  const GLint* value) {
    FORWARD_IF_GL(glProgramUniform1ivEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform2ivEXT(GLuint program, GLint location, GLsizei count,
                                  const GLint* value) {
    FORWARD_IF_GL(glProgramUniform2ivEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform3ivEXT(GLuint program, GLint location, GLsizei count,
                                  const GLint* value) {
    FORWARD_IF_GL(glProgramUniform3ivEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform4ivEXT(GLuint program, GLint location, GLsizei count,
                                  const GLint* value) {
    FORWARD_IF_GL(glProgramUniform4ivEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform1uivEXT(GLuint program, GLint location, GLsizei count,
                                   const GLuint* value) {
    FORWARD_IF_GL(glProgramUniform1uivEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform2uivEXT(GLuint program, GLint location, GLsizei count,
                                   const GLuint* value) {
    FORWARD_IF_GL(glProgramUniform2uivEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform3uivEXT(GLuint program, GLint location, GLsizei count,
                                   const GLuint* value) {
    FORWARD_IF_GL(glProgramUniform3uivEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniform4uivEXT(GLuint program, GLint location, GLsizei count,
                                   const GLuint* value) {
    FORWARD_IF_GL(glProgramUniform4uivEXT(program, location, count, value));
    (void)program; (void)location; (void)count; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix2fvEXT(GLuint program, GLint location, GLsizei count,
                                        GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix2fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix3fvEXT(GLuint program, GLint location, GLsizei count,
                                        GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix3fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix4fvEXT(GLuint program, GLint location, GLsizei count,
                                        GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix4fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix2x3fvEXT(GLuint program, GLint location, GLsizei count,
                                          GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix2x3fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix2x4fvEXT(GLuint program, GLint location, GLsizei count,
                                          GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix2x4fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix3x2fvEXT(GLuint program, GLint location, GLsizei count,
                                          GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix3x2fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix3x4fvEXT(GLuint program, GLint location, GLsizei count,
                                          GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix3x4fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix4x2fvEXT(GLuint program, GLint location, GLsizei count,
                                          GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix4x2fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glProgramUniformMatrix4x3fvEXT(GLuint program, GLint location, GLsizei count,
                                          GLboolean transpose, const GLfloat* value) {
    FORWARD_IF_GL(
        glProgramUniformMatrix4x3fvEXT(program, location, count, transpose, value));
    (void)program; (void)location; (void)count; (void)transpose; (void)value;
    notHere("separate shader objects are not implemented on the Metal backend");
}

void ios32_glCopyTextureLevelsAPPLE(GLuint destinationTexture, GLuint sourceTexture,
                                    GLint sourceBaseLevel, GLsizei sourceLevelCount) {
    FORWARD_IF_GL(glCopyTextureLevelsAPPLE(destinationTexture, sourceTexture,
                                           sourceBaseLevel, sourceLevelCount));
    (void)destinationTexture; (void)sourceTexture; (void)sourceBaseLevel;
    (void)sourceLevelCount;
    notHere("glCopyTextureLevelsAPPLE is not implemented on the Metal backend");
}

}  // extern "C"
