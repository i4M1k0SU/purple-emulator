// Part of core/src/metal_gl.mm: the entry points, glDrawArrays to glGetUniformLocation.
void ios32_glDrawArrays(GLenum mode, GLint first, GLsizei count) {
    FORWARD_IF_GL(glDrawArrays(mode, first, count));
    // Counted here rather than in drawCommon, and the difference is the point of
    // the census: this is the guest asking, before anything on this side has had
    // the chance to decline. drawCommon's own frame_draws starts past two of the
    // ways a draw can end, so it cannot answer "how many did the guest issue".
    ++S().frame_issued;
    drawCommon(mode, first, count, nullptr);
}

// The indices of glDrawElements and glDrawElementsInstanced, read and widened,
// and the draw.
static void drawIndexed(GLenum mode, GLsizei count, GLenum type, const void* indices,
                        GLsizei instances) {
    State& s = S();
    ++s.frame_issued;
    if (count <= 0) { drawVoid(); return; }
    const uint8_t* src = nullptr;
    // Zero when the indices are client-side, where nothing bounds them.
    size_t avail = 0;
    if (C().element_buffer) {
        auto b = s.buffers.find(C().element_buffer);
        if (b == s.buffers.end() || !b->second.buf) {
            // Silent until the census: an indexed draw whose element buffer this
            // side cannot find disappears with a GL error nobody reads. It is a
            // whole draw of content gone, and it is the shape a per-context
            // binding kept in one process-wide copy would take -- the buffer
            // bindings are still shared here where GL makes them a context's.
            drawLost(kLostNoIndex);
            setError(GL_INVALID_OPERATION);
            return;
        }
        uint32_t off = (uint32_t)(uintptr_t)indices;
        if (off > b->second.size) {
            drawLost(kLostNoIndex);
            setError(GL_INVALID_VALUE);
            return;
        }
        src = (const uint8_t*)[b->second.buf contents] + off;
        avail = b->second.size - off;
    } else {
        src = (const uint8_t*)indices;
    }
    if (!src) { drawLost(kLostNoIndex); setError(GL_INVALID_OPERATION); return; }
    int isize = type == GL_UNSIGNED_BYTE    ? 1
                : type == GL_UNSIGNED_SHORT ? 2
                : type == GL_UNSIGNED_INT   ? 4
                                            : 0;
    if (!isize) {
        once("unsupported index type");
        drawLost(kLostNoIndex);
        setError(GL_INVALID_ENUM);
        return;
    }
    if (avail && (size_t)count * isize > avail) {
        once("an indexed draw asks for more indices than the buffer holds");
        count = (GLsizei)(avail / isize);
        if (count <= 0) { drawVoid(); return; }
    }
    // Widened to one type on the way in so the gather has a single case to
    // answer, the same bargain the vertex attributes are read under.
    s.index_staging.assign((size_t)count, 0);
    for (GLsizei i = 0; i < count; ++i) {
        const uint8_t* p = src + (size_t)i * isize;
        if (isize == 1) {
            s.index_staging[i] = *p;
        } else if (isize == 2) {
            uint16_t v;
            memcpy(&v, p, 2);
            s.index_staging[i] = v;
        } else {
            uint32_t v;
            memcpy(&v, p, 4);
            s.index_staging[i] = v;
        }
    }
    drawCommon(mode, 0, count, s.index_staging.data(), instances);
}

void ios32_glDrawElements(GLenum mode, GLsizei count, GLenum type, const void* indices) {
    FORWARD_IF_GL(glDrawElements(mode, count, type, indices));
    drawIndexed(mode, count, type, indices, 1);
}

void ios32_glFinish(void) {
    FORWARD_IF_GL(glFinish());
    flushCommands();
}

void ios32_glFlush(void) {
    FORWARD_IF_GL(glFlush());
    flushCommands(false);
}

void ios32_glFramebufferRenderbuffer(GLenum target, GLenum attachment,
                                     GLenum renderbuffertarget, GLuint renderbuffer) {
    FORWARD_IF_GL(glFramebufferRenderbuffer(target, attachment, renderbuffertarget, renderbuffer));
    State& s = S();
    if (!C().bound_fbo) { once("the default framebuffer's attachments are fixed"); return; }
    Fbo& f = s.framebuffers[C().bound_fbo];
    if (attachment == GL_COLOR_ATTACHMENT0) {
        f.color_rbo = renderbuffer;
        f.color_tex = 0;
        f.color_unrenderable = false;
    } else if (attachment == GL_DEPTH_ATTACHMENT || attachment == GL_DEPTH_STENCIL_ATTACHMENT) {
        f.depth_rbo = renderbuffer;
        f.depth_tex = 0;
    } else if (attachment == GL_STENCIL_ATTACHMENT) {
        f.stencil_rbo = renderbuffer;
    }
    // Stencil goes nowhere else; see the stencil entry points for why.
    resolveTarget();
}

void ios32_glFramebufferTexture2D(GLenum target, GLenum attachment, GLenum textarget,
                                  GLuint texture, GLint level) {
    FORWARD_IF_GL(glFramebufferTexture2D(target, attachment, textarget, texture, level));
    State& s = S();
    if (textarget != GL_TEXTURE_2D) { once("only a 2D texture can be drawn into"); return; }
    if (!C().bound_fbo) { once("the default framebuffer's attachments are fixed"); return; }
    // A level above zero would mean drawing into a mip, which is a texture view
    // of its own; the level is recorded so that a guest reading it back gets
    // what it set, but the pass is against the whole texture.
    if (level != 0) once("only level zero of a texture can be drawn into");
    Fbo& f = s.framebuffers[C().bound_fbo];
    if (attachment == GL_COLOR_ATTACHMENT0) {
        // A texture the guest gave a single-channel base format is not one Metal
        // will open a pass against -- usageFor withholds the render-target usage
        // from a swizzled texture -- and ES 2.0 does not make GL_LUMINANCE or
        // GL_ALPHA colour-renderable either. But the attach itself is no error
        // in ES 2.0: colour-renderability is a completeness rule, and the
        // driver answers it at glCheckFramebufferStatus, with
        // INCOMPLETE_ATTACHMENT. Ogre finds out which formats it can render to
        // exactly that way, attaching one of each and asking; refused here with
        // INVALID_OPERATION, its renderer took the error for a failure and the
        // launch ended in an uncaught runtime_error. Nothing is attached for
        // the pass -- a descriptor Metal rejects is a dead process -- and the
        // framebuffer says incomplete until it is given something else.
        auto it = s.textures.find(texture);
        if (texture && it != s.textures.end() && it->second.tex &&
            !(it->second.tex.usage & MTLTextureUsageRenderTarget)) {
            once("a single-channel texture cannot be drawn into; its framebuffer is incomplete");
            f.color_tex = 0;
            f.color_rbo = 0;
            f.color_unrenderable = true;
            resolveTarget();
            return;
        }
        f.color_unrenderable = false;
        f.color_tex = texture;
        f.color_rbo = 0;
        f.color_level = level;
    } else if (attachment == GL_DEPTH_ATTACHMENT || attachment == GL_DEPTH_STENCIL_ATTACHMENT) {
        f.depth_tex = texture;
        f.depth_rbo = 0;
    }
    resolveTarget();
}

void ios32_glFrontFace(GLenum mode) {
    FORWARD_IF_GL(glFrontFace(mode));
    if (!taken(mode == GL_CW || mode == GL_CCW)) return;
    C().front_face = mode;
}

void ios32_glGenBuffers(GLsizei n, GLuint* buffers) {
    FORWARD_IF_GL(glGenBuffers(n, buffers));
    for (GLsizei i = 0; buffers && i < n; ++i) buffers[i] = S().buffer_names.take();
}

void ios32_glGenFramebuffers(GLsizei n, GLuint* framebuffers) {
    FORWARD_IF_GL(glGenFramebuffers(n, framebuffers));
    for (GLsizei i = 0; framebuffers && i < n; ++i) framebuffers[i] = S().framebuffer_names.take();
}

void ios32_glGenRenderbuffers(GLsizei n, GLuint* renderbuffers) {
    FORWARD_IF_GL(glGenRenderbuffers(n, renderbuffers));
    for (GLsizei i = 0; renderbuffers && i < n; ++i) renderbuffers[i] = S().renderbuffer_names.take();
}

void ios32_glGenTextures(GLsizei n, GLuint* textures) {
    FORWARD_IF_GL(glGenTextures(n, textures));
    for (GLsizei i = 0; textures && i < n; ++i) {
        textures[i] = S().texture_names.take();
        S().textures[textures[i]] = Tex();
    }
}

// Whether a Metal format is one of the four PVRTC ones.
static bool isPvrtcFormat(MTLPixelFormat f) {
    return f == MTLPixelFormatPVRTC_RGB_4BPP || f == MTLPixelFormatPVRTC_RGB_2BPP ||
           f == MTLPixelFormatPVRTC_RGBA_4BPP || f == MTLPixelFormatPVRTC_RGBA_2BPP;
}

void ios32_glGenerateMipmap(GLenum target) {
    FORWARD_IF_GL(glGenerateMipmap(target));
    State& s = S();
    // A cube map generates all six faces from one call, which is what Metal's
    // generateMipmapsForTexture: does for a texture with six slices.
    if (target != GL_TEXTURE_2D && target != GL_TEXTURE_CUBE_MAP) {
        once("only GL_TEXTURE_2D and GL_TEXTURE_CUBE_MAP are implemented");
        return;
    }
    Tex* t = boundTexture(target);
    if (!t || !t->tex) { setError(GL_INVALID_OPERATION); return; }
    // Two textures ES 2.0 makes no mipmaps of, refused as the device refused
    // them, GL_INVALID_OPERATION, and left one level: a compressed one -- a
    // PVRTC texture decoded on this side is one still -- and one whose sides
    // are not powers of two. The second was downsampled here, which no iPhone
    // did; with no levels made, the sampler keeps to level zero (see
    // max_level), where the device's mipmapped filter would have found the
    // texture incomplete.
    const bool pow2 = t->w > 0 && t->h > 0 && (t->w & (t->w - 1)) == 0 &&
                      (t->h & (t->h - 1)) == 0;
    if (t->pvrtc_decoded || isPvrtcFormat(t->fmt) || !pow2) {
        setError(GL_INVALID_OPERATION);
        return;
    }
    if (t->tex.mipmapLevelCount <= 1) return;
    if (t->fmt != MTLPixelFormatRGBA8Unorm) {
        // A compressed image was refused above: a PVRTC one arrives with
        // whatever chain the file it came from was built with, and there is
        // no filtering step to run over blocks that are already compressed.
        //
        // A single- or two-channel image is declined here, without an error,
        // for a reason of this side's and could be answered: the downsample is a render pass the blit encoder
        // runs, so the texture would need MTLTextureUsageRenderTarget, and that
        // is the usage usageFor withholds from a swizzled texture. What is given
        // up is mip levels for a GL_LUMINANCE or GL_ALPHA texture, which leaves
        // it sampled at level zero everywhere -- aliasing at distance rather
        // than the black flicker sampling levels that were never written gives.
        // Nothing measured asks for it; the day something does, the answer is a
        // second unswizzled texture to downsample through.
        once("mipmaps cannot be generated for a single-channel texture");
        return;
    }
    // A blit and a render pass cannot be encoded at once, so an open pass is
    // closed around the downsample. It reopens on the next draw with its load
    // action set to preserve, which the deferred-clear bookkeeping already
    // arranges, so the frame in progress loses nothing by being interrupted.
    // Before the first frame there is no command buffer to borrow and the work
    // goes on one of its own, which has to be waited for because nothing else
    // will.
    LocalPool pool;
    bool borrowed = s.cmd != nil;
    id<MTLCommandBuffer> cmd = borrowed ? s.cmd : [s.queue commandBuffer];
    if (borrowed) endEncoder();
    if (!cmd) return;
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    [blit generateMipmapsForTexture:t->tex];
    [blit endEncoding];
    if (!borrowed) {
        noteGpuTimeOf(cmd);
        [cmd commit];
        [cmd waitUntilCompleted];
    }
    // The sampler asks for mip filtering only where levels exist to sample, so
    // it has to be told they now do.
    t->max_level = (int)t->tex.mipmapLevelCount - 1;
    t->levels_frame = ~0ull;
    t->kept.clear();
    t->smp_dirty = true;
}

// The attributes a program reports, which are the ones its vertex stage reads.
//
// As with the uniforms below: a driver drops an attribute nothing reads when
// it links, so glGetAttribLocation answers -1 for it and the active list
// leaves it out. Every declared attribute was answered with a location, and
// an engine that works out which vertex streams a shader needs from those
// answers was told the shader needs all it declares. One checks that against
// the streams its mesh has before every draw, found a shader "needing" a
// normal and a second texture coordinate its mesh never had, and drew the
// whole frame with its error shader instead.
//
// Only the answers change. The vertex input and the indices are as they were:
// a guest that fixed a location with glBindAttribLocation and feeds it without
// asking is still read.
//
// IOS32_ACTIVE_ATTRIBS=0 answers for every declared attribute again, for
// telling whether a picture that changed changed because of this.
static bool attributeIsActive(const GlslAttribute& a) {
    static const bool every = [] {
        const char* v = getenv("IOS32_ACTIVE_ATTRIBS");
        return v && v[0] == '0' && !v[1];
    }();
    return a.active || every;
}

static const GlslAttribute* activeAttribute(const GlslProgram& t, GLuint index) {
    for (const GlslAttribute& a : t.attributes) {
        if (!attributeIsActive(a)) continue;
        if (index-- == 0) return &a;
    }
    return nullptr;
}

void ios32_glGetActiveAttrib(GLuint program, GLuint index, GLsizei bufSize, GLsizei* length,
                             GLint* size, GLenum* type, GLchar* name) {
    FORWARD_IF_GL(glGetActiveAttrib(program, index, bufSize, length, size, type, name));
    auto it = S().programs.find(program);
    const GlslAttribute* found =
        it == S().programs.end() ? nullptr : activeAttribute(it->second.t, index);
    if (!found) {
        setError(GL_INVALID_VALUE);
        copyString(std::string(), bufSize, length, name);
        return;
    }
    const GlslAttribute& a = *found;
    // An attribute cannot be an array in GLSL ES 1.00, so there is only ever
    // one of it, a matrix too: its columns are what its type says.
    if (size) *size = 1;
    if (type) *type = attributeType(a);
    copyString(a.name, bufSize, length, name);
}

// The uniforms a program reports, which are the ones it reads.
//
// GL calls a uniform active when the linked program uses it, and enumerates
// only those: a declaration nothing reads is gone by the time a driver has
// compiled the shader, and asks for its location answer -1. Every uniform the
// source declared was being reported, and an app that keeps a table of the
// names it sets is entitled to assume each one it is told about is in it.
// One does: its shader declares a uniform it never reads, its own table has no
// such name, and the lookup that found nothing was dereferenced.
static bool uniformIsActive(const GlslUniform& u) { return u.in_vertex || u.in_fragment; }

static const GlslUniform* activeUniform(const GlslProgram& t, GLuint index) {
    for (const GlslUniform& u : t.uniforms) {
        if (!uniformIsActive(u)) continue;
        if (index-- == 0) return &u;
    }
    return nullptr;
}

// The name a uniform is reported by: an array's with "[0]" after it, one of a
// single element too. ES 2.0 left the suffix to the driver, ES 3.0 made it the
// rule, and the drivers iOS shipped gave it -- Unity's player, written against
// them, takes a uniform of more than one element whose name does not end in
// "[0]" for "GLSL: unsupported array parameter" and never sets it. Unity's
// lights (unity_LightColor, unity_LightPosition, unity_SpotDirection,
// unity_WorldToShadow) are all such arrays. glGetUniformLocation takes the name
// either way.
static std::string reportedUniformName(const GlslUniform& u) {
    return u.is_array ? u.name + "[0]" : u.name;
}

void ios32_glGetActiveUniform(GLuint program, GLuint index, GLsizei bufSize, GLsizei* length,
                              GLint* size, GLenum* type, GLchar* name) {
    FORWARD_IF_GL(glGetActiveUniform(program, index, bufSize, length, size, type, name));
    auto it = S().programs.find(program);
    const GlslUniform* found =
        it == S().programs.end() ? nullptr : activeUniform(it->second.t, index);
    if (!found) {
        setError(GL_INVALID_VALUE);
        copyString(std::string(), bufSize, length, name);
        return;
    }
    const GlslUniform& u = *found;
    if (size) *size = u.listed;
    if (type) *type = uniformType(u);
    copyString(reportedUniformName(u), bufSize, length, name);
}

GLint ios32_glGetAttribLocation(GLuint program, const GLchar* name) {
    FORWARD_IF_GL_R(glGetAttribLocation(program, name));
    auto it = S().programs.find(program);
    if (it == S().programs.end() || !name || !it->second.linked) return -1;
    for (const GlslAttribute& a : it->second.t.attributes)
        if (a.name == name) return attributeIsActive(a) ? a.index : -1;
    return -1;
}

GLenum ios32_glGetError(void) {
    FORWARD_IF_GL_R(glGetError());
    GLenum e = S().error;
    S().error = GL_NO_ERROR;
    return e;
}

// ES 1.1's two smooth ranges, which ES 2.0's header does not name, and the
// anisotropy extension's limit.
constexpr GLenum kSmoothPointSizeRange = 0x0B12, kSmoothLineWidthRange = 0x0B22;
constexpr GLenum kMaxTextureMaxAnisotropy = 0x84FF;

// ES 1.1's paletted formats, GL_PALETTE4_RGB8_OES to GL_PALETTE8_RGB5_A1_OES,
// which ES 2.0's header does not name either: see expandPalettedTexture.
constexpr GLenum kFirstPalettedFormat = 0x8B90, kLastPalettedFormat = 0x8B99;

// The most words ios32_glGetIntegerv writes for one name: the compressed
// formats of an ES 1.1 context, four PVRTC and ten paletted. Every caller that
// asks it on a guest's behalf without knowing the name reads into this many.
constexpr int kMostIntegerWords = 16;

// Whether the context the guest has current was asked for at ES 1.1.
static bool guestContextIsES1() { return contextAPI() == 1; }

// The sizes a point and a line may be drawn at, a smallest and a largest.
// A point is whatever gl_PointSize says, up to the 511 the iPhone's GPU gave
// -- the translator hands gl_PointSize to Metal's [[point_size]] -- so that is
// the range. A line is one pixel wide whatever glLineWidth says: Metal draws
// no other, so the range is a point, where the device said 1 to 16. Saying 16
// would be telling a guest that checks first that a wide line is there to be
// had, and it would draw thin ones where it could have drawn quads.
static void pointAndLineRange(GLenum pname, GLfloat out[2]) {
    const bool point = pname == GL_ALIASED_POINT_SIZE_RANGE || pname == kSmoothPointSizeRange;
    out[0] = 1.0f;
    out[1] = point ? 511.0f : 1.0f;
}

// GL_DEPTH_BITS and GL_STENCIL_BITS of the framebuffer bound, by what the
// guest attached: a depth renderbuffer by the internal format it was given
// -- 16, 24, 24 with 8 of stencil, 32 -- a depth texture as 24, and 8 of
// stencil from GL_STENCIL_INDEX8 at the stencil attachment; none where it
// attached none, as a draw there has no depth test either (see
// check_a_framebuffer_without_depth_has_no_depth_test). Framebuffer zero is
// 24 and 8, which is what the device said of it with nothing behind it.
static void depthAndStencilBits(int* depth, int* stencil) {
    State& s = S();
    *depth = 24;
    *stencil = 8;
    if (!C().bound_fbo) return;
    *depth = *stencil = 0;
    auto it = s.framebuffers.find(C().bound_fbo);
    if (it == s.framebuffers.end()) return;
    const Fbo& f = it->second;
    auto internal = [&](GLuint name) -> GLenum {
        auto r = s.renderbuffers.find(name);
        return name && r != s.renderbuffers.end() ? r->second.internal : 0;
    };
    switch (internal(f.depth_rbo)) {
        case GL_DEPTH_COMPONENT16: *depth = 16; break;
        case GL_DEPTH_COMPONENT24_OES: *depth = 24; break;
        case GL_DEPTH_COMPONENT32_OES: *depth = 32; break;
        case GL_DEPTH24_STENCIL8_OES: *depth = 24; *stencil = 8; break;
        case GL_STENCIL_INDEX8: *stencil = 8; break;
        default: break;
    }
    if (f.depth_tex) {
        auto t = s.textures.find(f.depth_tex);
        if (t != s.textures.end() && t->second.depth) {
            *depth = 24;
            if (t->second.base == GL_DEPTH_STENCIL_OES) *stencil = 8;
        }
    }
    const GLenum alone = internal(f.stencil_rbo);
    if (alone == GL_STENCIL_INDEX8 || alone == GL_DEPTH24_STENCIL8_OES) *stencil = 8;
}

// How many values each glGet gives for a name.
static GLint valuesOf(GLenum pname);

// Whether a name glGet has here is one the context's API has. An iPhone 5 was
// asked all sixty-five thousand of either API
// (tools/devprobe/cases/fw_gles_state.h), and a name of the other's, or of ES
// 3.0's, is GL_INVALID_ENUM there: an engine that asks after one takes the
// error for "there is none", and an answer for a feature to use.
static bool namedHere(GLenum pname) {
    switch (pname) {
        case kSmoothPointSizeRange:
        case kSmoothLineWidthRange: return contextAPI() != 2;
        case GL_NUM_PROGRAM_BINARY_FORMATS:
        case GL_MAX_DRAW_BUFFERS:
        case GL_MAX_UNIFORM_BLOCK_SIZE:
        case GL_MAX_VERTEX_UNIFORM_COMPONENTS:
        case GL_RASTERIZER_DISCARD:
            return contextAPI() == 0 || contextAPI() == 3;
        case GL_BLEND_COLOR:
        case GL_STENCIL_BACK_FUNC:
        case GL_STENCIL_BACK_FAIL:
        case GL_STENCIL_BACK_PASS_DEPTH_FAIL:
        case GL_STENCIL_BACK_PASS_DEPTH_PASS:
        case GL_STENCIL_BACK_REF:
        case GL_STENCIL_BACK_VALUE_MASK:
        case GL_STENCIL_BACK_WRITEMASK:
        case GL_TEXTURE_BINDING_CUBE_MAP:
        case GL_MAX_CUBE_MAP_TEXTURE_SIZE:
        case GL_MAX_TEXTURE_IMAGE_UNITS:
        case GL_MAX_VERTEX_TEXTURE_IMAGE_UNITS:
        case GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS:
        case GL_MAX_VERTEX_UNIFORM_VECTORS:
        case GL_MAX_VARYING_VECTORS:
        case GL_MAX_FRAGMENT_UNIFORM_VECTORS:
        case GL_FRAGMENT_SHADER_DERIVATIVE_HINT_OES:
        case GL_CURRENT_PROGRAM:
        case GL_SHADER_BINARY_FORMATS:
        case GL_NUM_SHADER_BINARY_FORMATS:
        case GL_SHADER_COMPILER:
        case GL_MAX_SERVER_WAIT_TIMEOUT:
        case 0x825A:  // GL_PROGRAM_PIPELINE_BINDING_EXT
        case 0x8A52:  // GL_FRAGMENT_SHADER_DISCARDS_SAMPLES_EXT
            return contextAPI() != 1;
        default: return true;
    }
}

// GL's state that is a float: how many values, or 0 for a name of none of it.
// `fraction` says how the value is an integer: see wholeOfGl.
static int floatState(GLenum pname, GLfloat* out, bool* fraction) {
    *fraction = false;
    if (!namedHere(pname)) return 0;
    const GlContext& c = C();
    switch (pname) {
        case GL_COLOR_CLEAR_VALUE:
            for (int i = 0; i < 4; ++i) out[i] = (GLfloat)c.clear_rgba[i];
            *fraction = true;
            return 4;
        case GL_BLEND_COLOR:
            for (int i = 0; i < 4; ++i) out[i] = c.blend_color[i];
            *fraction = true;
            return 4;
        case GL_DEPTH_RANGE:
            out[0] = c.depth_range[0];
            out[1] = c.depth_range[1];
            *fraction = true;
            return 2;
        case GL_DEPTH_CLEAR_VALUE:
            *out = (GLfloat)c.clear_depth;
            *fraction = true;
            return 1;
        case GL_LINE_WIDTH: *out = c.line_width; return 1;
        case GL_POLYGON_OFFSET_FACTOR: *out = c.polygon_offset_factor; return 1;
        case GL_POLYGON_OFFSET_UNITS: *out = c.polygon_offset_units; return 1;
        case GL_SAMPLE_COVERAGE_VALUE: *out = c.sample_coverage; return 1;
        // The ranges, two values each, the ES 1.1 smooth ones beside the
        // aliased: see pointAndLineRange.
        case GL_ALIASED_LINE_WIDTH_RANGE:
        case GL_ALIASED_POINT_SIZE_RANGE:
        case kSmoothPointSizeRange:
        case kSmoothLineWidthRange: pointAndLineRange(pname, out); return 2;
        // GL_EXT_texture_filter_anisotropic, which the extension list names:
        // a float, and at least two by the extension's own text. The zero the
        // integer default gave is not a value the extension allows. Two is
        // what the SGX543 said.
        case kMaxTextureMaxAnisotropy: *out = 2.0f; return 1;
        default: return 0;
    }
}

static bool integerState(GLenum pname, GLint* params);

// Defined in the next part; integerState asks it.
GLboolean ios32_glIsEnabled(GLenum cap);

// Integer state asked for as floats is the integer, converted, by GL's own
// rule: a texture loader that asks GL_MAX_TEXTURE_SIZE through glGetFixedv --
// which the bridge answers from here -- halves a picture until it fits. As
// many values as the name has, and no more: the guest sized its buffer for
// the name it asked about.
void ios32_glGetFloatv(GLenum pname, GLfloat* params) {
    FORWARD_IF_GL(glGetFloatv(pname, params));
    if (!params) return;
    bool fraction = false;
    if (floatState(pname, params, &fraction)) return;
    GLint v[kMostIntegerWords] = {};
    if (!integerState(pname, v)) return;
    // The stencil's masks are the one state that is unsigned.
    const bool mask = pname == GL_STENCIL_VALUE_MASK || pname == GL_STENCIL_WRITEMASK ||
                      pname == GL_STENCIL_BACK_VALUE_MASK || pname == GL_STENCIL_BACK_WRITEMASK;
    for (GLint i = 0; i < valuesOf(pname); ++i) params[i] = mask ? (GLfloat)(GLuint)v[i] : (GLfloat)v[i];
}

void ios32_glGetFramebufferAttachmentParameteriv(GLenum target, GLenum attachment,
                                                 GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetFramebufferAttachmentParameteriv(target, attachment, pname, params));
    if (!params) return;
    State& s = S();
    auto it = s.framebuffers.find(C().bound_fbo);
    const Fbo* f = it == s.framebuffers.end() ? nullptr : &it->second;
    GLuint tex = 0, rbo = 0;
    if (f && attachment == GL_DEPTH_ATTACHMENT) { tex = f->depth_tex; rbo = f->depth_rbo; }
    else if (f) { tex = f->color_tex; rbo = f->color_rbo; }
    switch (pname) {
        case GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE:
            *params = tex ? GL_TEXTURE : GL_RENDERBUFFER;
            break;
        // The name the guest itself attached. A guest asking the same question
        // twice has to be given the same answer both times, or it concludes the
        // framebuffer it is holding is not the one it bound -- and one that
        // attached nothing is looking at the screen, whose renderbuffer this
        // has always called 1.
        case GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME:
            *params = (GLint)(tex ? tex : rbo ? rbo : 1);
            break;
        case GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL:
            *params = f && tex ? f->color_level : 0;
            break;
        // EXT_sRGB: whether what is drawn into the attachment is encoded.
        case GL_FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING_EXT: {
            id<MTLTexture> t = nil;
            if (tex && s.textures.count(tex)) t = s.textures[tex].tex;
            else if (rbo && s.renderbuffers.count(rbo)) t = s.renderbuffers[rbo].tex;
            *params = t.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ? GL_SRGB_EXT : GL_LINEAR;
            break;
        }
        default: *params = 0; break;
    }
}

// GL's state that is an integer, an enum or a switch: false for a name that is
// none, with the error raised and nothing written, as on the device.
static bool integerState(GLenum pname, GLint* params) {
    if (!taken(namedHere(pname))) return false;
    State& s = S();
    switch (pname) {
        case GL_MAX_TEXTURE_SIZE: *params = maxTextureSize(); break;
        // The shader limits as the SGX543 under iOS 9 gave them: eight texture
        // units for either stage and for both together, 128 uniform vectors
        // for a vertex shader and 64 for a fragment one, eight varyings. Metal
        // takes more of each, and this said 16, 1024 and 15; an engine sizes
        // its skinning palette, its light count and its shader variants by
        // these, and the ones it was written and tested against are the
        // device's. Nothing here enforces them -- a shader that declares more
        // is translated as it was.
        case GL_MAX_TEXTURE_IMAGE_UNITS:
        case GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS: *params = 8; break;
        case GL_MAX_VERTEX_ATTRIBS: *params = 16; break;
        case GL_MAX_VERTEX_UNIFORM_VECTORS: *params = 128; break;
        case GL_MAX_FRAGMENT_UNIFORM_VECTORS: *params = 64; break;
        case GL_MAX_VARYING_VECTORS: *params = 8; break;
        case GL_MAX_RENDERBUFFER_SIZE: *params = maxTextureSize(); break;
        // The bits of subpixel precision a vertex position is snapped to,
        // which ES 2.0 sets at four at the least and the device said four.
        // The zero this answered is below what any implementation may say.
        case GL_SUBPIXEL_BITS: *params = 4; break;
        case GL_PACK_ALIGNMENT: *params = C().pack_alignment; break;
        // Two values, a width and a height: a viewport can be as large as the
        // largest thing there is to draw into. This fell to the zero of the
        // default, which wrote one word. A runtime that takes the smallest of
        // this pair, the texture limit and the renderbuffer limit as the
        // largest back buffer it may make, and refuses to make a 3D context
        // at all under 2048, read "no device support" from that zero and from
        // the second word it had cleared itself.
        case GL_MAX_VIEWPORT_DIMS:
            params[0] = params[1] = maxTextureSize();
            break;
        case GL_VIEWPORT:
            for (int i = 0; i < 4; ++i) params[i] = C().viewport[i];
            break;
        case GL_SCISSOR_BOX:
            for (int i = 0; i < 4; ++i) params[i] = C().scissor[i];
            break;
        case GL_CURRENT_PROGRAM: *params = (GLint)C().program; break;
        case GL_FRAMEBUFFER_BINDING: *params = (GLint)C().bound_fbo; break;
        case GL_RENDERBUFFER_BINDING: *params = (GLint)(C().bound_rbo ? C().bound_rbo : 1); break;
        case GL_TEXTURE_BINDING_2D: *params = (GLint)C().unit_texture[C().active_unit]; break;
        // What glPixelStorei was last told, for a caller that means to put it
        // back: see the GLKTextureLoader stand-in.
        case GL_UNPACK_ALIGNMENT: *params = C().unpack_alignment; break;
        case GL_TEXTURE_BINDING_CUBE_MAP: *params = (GLint)C().unit_cube[C().active_unit]; break;
        case GL_ARRAY_BUFFER_BINDING: *params = (GLint)C().array_buffer; break;
        // Asked by the bridge before every indexed draw, to decide whether the
        // last argument is a pointer into the guest or an offset into this
        // buffer. It used to keep its own copy of the answer and the two came
        // apart; see the note there.
        case GL_ELEMENT_ARRAY_BUFFER_BINDING:
            *params = (GLint)C().element_buffer;
            break;
        case GL_ACTIVE_TEXTURE: *params = GL_TEXTURE0 + C().active_unit; break;
        // The three limits ios32_glDrawBuffers, ios32_glReadBuffer and
        // ios32_glRenderbufferStorageMultisample enforce, said out loud so that
        // a guest which asks first meets the same number the call would refuse
        // it by. Zero -- what the default below would answer -- is not a legal
        // value for any of them and reads as "this implementation is broken"
        // rather than as "this implementation is small".
        case GL_MAX_DRAW_BUFFERS:
        case GL_MAX_COLOR_ATTACHMENTS:
        case GL_MAX_SAMPLES: *params = 1; break;
        // And the one that has to stay zero: no program binary format exists
        // here, which is what makes ios32_glProgramBinary's refusal the
        // specified answer rather than a decline.
        case GL_NUM_PROGRAM_BINARY_FORMATS: *params = 0; break;
        // How long the GPU may be kept at a glWaitSync: none, because it is
        // never kept there. See ios32_glWaitSync.
        case GL_MAX_SERVER_WAIT_TIMEOUT: *params = 0; break;
        // Whether a shader can be compiled from source here, which it can: an
        // ES 2.0 implementation that compiles says GL_TRUE, as every iPhone
        // did. The default below said no, and a runtime that asks after
        // glCreateShader takes no for "use no shader" -- it made no program,
        // and its stage was a clear colour and nothing drawn on it. Asked
        // through glGetBooleanv too, whose default comes here.
        case GL_SHADER_COMPILER: *params = GL_TRUE; break;
        // The formats ios32_glCompressedTexImage2D takes: the four the
        // extension string names, and none when IOS32_NOPVRTC withholds it.
        // An engine can ask here rather than read the string. One builds its
        // table of uploadable formats from this list, so the zero the default
        // answered told it no PVRTC texture could be uploaded. Its fallback
        // converts only some of them, answers null for the rest, and the next
        // line calls through that null.
        //
        // And in an ES 1.1 context the ten paletted formats after them, which
        // ios32_glCompressedTexImage2D expands (see expandPalettedTexture):
        // GL_OES_compressed_paletted_texture is part of ES 1.1, and the
        // device's ES 1.1 context listed the four and the ten, fourteen in that
        // order. Its ES 2.0 context listed the four alone, and so does this.
        case GL_NUM_COMPRESSED_TEXTURE_FORMATS:
            *params = (s.extensions_string.find("pvrtc") != std::string::npos ? 4 : 0) +
                      (guestContextIsES1()
                           ? GLint(kLastPalettedFormat - kFirstPalettedFormat + 1)
                           : 0);
            break;
        case GL_COMPRESSED_TEXTURE_FORMATS: {
            // An array as long as the count above, and so nothing at all
            // when that is zero.
            GLint n = 0;
            if (s.extensions_string.find("pvrtc") != std::string::npos) {
                params[n++] = GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG;
                params[n++] = GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG;
                params[n++] = GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG;
                params[n++] = GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG;
            }
            if (guestContextIsES1()) {
                for (GLenum f = kFirstPalettedFormat; f <= kLastPalettedFormat; ++f)
                    params[n++] = GLint(f);
            }
            break;
        }
        // The framebuffer's own shape. These used to fall to the zero below,
        // and a zero here does not read as "this side does not track it" -- it
        // reads as "there is no such buffer". A guest told GL_DEPTH_BITS is 0
        // has been told it has no depth buffer, and a guest can ask for all of
        // these. The names are spelled numerically because they are ES 1.1's
        // and the ES 2.0 headers this file compiles against dropped them.
        case 0x0D52:    // GL_RED_BITS
        case 0x0D53:    // GL_GREEN_BITS
        case 0x0D54:    // GL_BLUE_BITS
        case 0x0D55: {  // GL_ALPHA_BITS
            int r = 8, g = 8, b = 8, al = 8;
            switch (s.rt_fmt) {
                case MTLPixelFormatB5G6R5Unorm: r = 5; g = 6; b = 5; al = 0; break;
                case MTLPixelFormatBGR5A1Unorm: r = 5; g = 5; b = 5; al = 1; break;
                case MTLPixelFormatABGR4Unorm: r = g = b = al = 4; break;
                default: break;
            }
            *params = pname == 0x0D52 ? r : pname == 0x0D53 ? g
                      : pname == 0x0D54 ? b : al;
            break;
        }
        // The depth and stencil the bound framebuffer has, as the guest asked
        // for them: see depthAndStencilBits. Every depth buffer here is the one
        // Depth32Float_Stencil8 texture, and a guest that asked for 24 bits of
        // depth and no stencil, told 32 and 8, was told of a buffer it did not
        // make.
        case 0x0D56:    // GL_DEPTH_BITS
        case 0x0D57: {  // GL_STENCIL_BITS
            int depth = 0, stencil = 0;
            depthAndStencilBits(&depth, &stencil);
            *params = pname == 0x0D56 ? depth : stencil;
            break;
        }
        case 0x80A8: *params = 0; break;   // GL_SAMPLE_BUFFERS
        case 0x80A9: *params = 0; break;   // GL_SAMPLES
        case 0x851C: *params = maxTextureSize(); break;  // GL_MAX_CUBE_MAP_TEXTURE_SIZE
        // The pair glReadPixels takes beside RGBA and GL_UNSIGNED_BYTE, which
        // is that pair again here. Asked with no framebuffer to read -- zero
        // bound in an EAGL context, or one that is not complete -- it is
        // GL_INVALID_FRAMEBUFFER_OPERATION, as the device answered, and
        // nothing is written: what the device wrote there was no format.
        case 0x8B9B:    // IMPLEMENTATION_COLOR_READ_FORMAT
        case 0x8B9A: {  // IMPLEMENTATION_COLOR_READ_TYPE
            if (ios32_glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
                setError(GL_INVALID_FRAMEBUFFER_OPERATION);
                return false;
            }
            *params = pname == 0x8B9B ? GL_RGBA : GL_UNSIGNED_BYTE;
            break;
        }
        case 0x85B5: *params = (GLint)C().bound_vao; break;  // GL_VERTEX_ARRAY_BINDING
        case 0x8B4C: *params = 8; break;      // MAX_VERTEX_TEXTURE_IMAGE_UNITS
        case 0x8B4A: *params = 4096; break;   // MAX_VERTEX_UNIFORM_COMPONENTS
        case 0x8A30: *params = 65536; break;  // MAX_UNIFORM_BLOCK_SIZE
        // The rasteriser and the depth/stencil state, read back from what the
        // draws are actually run under rather than from the driver, which is
        // not the one holding it.
        case GL_CULL_FACE_MODE: *params = (GLint)C().cull_face; break;
        case GL_FRONT_FACE: *params = (GLint)C().front_face; break;
        case GL_DEPTH_FUNC: *params = (GLint)C().depth_key.func; break;
        case GL_STENCIL_FUNC: *params = (GLint)C().depth_key.front.func; break;
        case GL_STENCIL_VALUE_MASK:
            *params = (GLint)C().depth_key.front.read_mask;
            break;
        case GL_STENCIL_WRITEMASK:
            *params = (GLint)C().depth_key.front.write_mask;
            break;
        case GL_STENCIL_FAIL: *params = (GLint)C().depth_key.front.sfail; break;
        case GL_STENCIL_PASS_DEPTH_FAIL:
            *params = (GLint)C().depth_key.front.zfail;
            break;
        case GL_STENCIL_PASS_DEPTH_PASS:
            *params = (GLint)C().depth_key.front.zpass;
            break;
        // Held to what the framebuffer's stencil has bits for, as the draws
        // hold it: nought where it has none, which is what the device says.
        case GL_STENCIL_REF:
        case GL_STENCIL_BACK_REF: {
            int depth = 0, stencil = 0;
            depthAndStencilBits(&depth, &stencil);
            const GLint ref = pname == GL_STENCIL_REF ? C().stencil_ref : C().stencil_ref_back;
            *params = std::min(std::max(ref, 0), (1 << stencil) - 1);
            break;
        }
        case GL_STENCIL_BACK_FUNC: *params = (GLint)C().depth_key.back.func; break;
        case GL_STENCIL_BACK_VALUE_MASK: *params = (GLint)C().depth_key.back.read_mask; break;
        case GL_STENCIL_BACK_WRITEMASK: *params = (GLint)C().depth_key.back.write_mask; break;
        case GL_STENCIL_BACK_FAIL: *params = (GLint)C().depth_key.back.sfail; break;
        case GL_STENCIL_BACK_PASS_DEPTH_FAIL: *params = (GLint)C().depth_key.back.zfail; break;
        case GL_STENCIL_BACK_PASS_DEPTH_PASS: *params = (GLint)C().depth_key.back.zpass; break;
        case GL_STENCIL_CLEAR_VALUE: *params = C().clear_stencil; break;
        case GL_BLEND_SRC_RGB: *params = (GLint)C().blend.src; break;
        case GL_BLEND_DST_RGB: *params = (GLint)C().blend.dst; break;
        case GL_BLEND_SRC_ALPHA: *params = (GLint)C().blend.src_a; break;
        case GL_BLEND_DST_ALPHA: *params = (GLint)C().blend.dst_a; break;
        case GL_BLEND_EQUATION_RGB: *params = (GLint)C().blend.eq; break;
        case GL_BLEND_EQUATION_ALPHA: *params = (GLint)C().blend.eq_a; break;
        case GL_GENERATE_MIPMAP_HINT: *params = (GLint)C().hint_mipmap; break;
        case GL_FRAGMENT_SHADER_DERIVATIVE_HINT_OES: *params = (GLint)C().hint_derivative; break;
        case GL_SAMPLE_COVERAGE_INVERT: *params = C().sample_coverage_invert; break;
        case GL_DEPTH_WRITEMASK: *params = C().depth_key.write; break;
        case GL_COLOR_WRITEMASK:
            for (int i = 0; i < 4; ++i) params[i] = (C().color_mask >> i) & 1;
            break;
        case GL_BLEND:
        case GL_CULL_FACE:
        case GL_DEPTH_TEST:
        case GL_DITHER:
        case GL_POLYGON_OFFSET_FILL:
        case GL_RASTERIZER_DISCARD:
        case GL_SAMPLE_ALPHA_TO_COVERAGE:
        case GL_SAMPLE_COVERAGE:
        case GL_SCISSOR_TEST:
        case GL_STENCIL_TEST: *params = ios32_glIsEnabled(pname); break;
        // GL_EXT_texture_lod_bias's largest, as the device had it.
        case 0x84FD: *params = 4; break;
        // One framebuffer is read and drawn: GL_READ_FRAMEBUFFER_BINDING_APPLE.
        case 0x8CAA: *params = (GLint)C().bound_fbo; break;
        // What there is none of, which the device answers as well: clip
        // distances, a bound pipeline of programs, a fragment shader that
        // discards samples, and binary formats of a shader, whose list is
        // empty.
        case 0x0D32:
        case 0x825A:
        case 0x8A52:
        case GL_NUM_SHADER_BINARY_FORMATS: *params = 0; break;
        case GL_SHADER_BINARY_FORMATS: break;
        default:
            setError(GL_INVALID_ENUM);
            return false;
    }
    return true;
}

static GLint valuesOf(GLenum pname) {
    switch (pname) {
        case GL_COLOR_CLEAR_VALUE:
        case GL_BLEND_COLOR:
        case GL_COLOR_WRITEMASK:
        case GL_VIEWPORT:
        case GL_SCISSOR_BOX: return 4;
        case GL_DEPTH_RANGE:
        case GL_MAX_VIEWPORT_DIMS:
        case GL_ALIASED_POINT_SIZE_RANGE:
        case GL_ALIASED_LINE_WIDTH_RANGE:
        case kSmoothPointSizeRange:
        case kSmoothLineWidthRange: return 2;
        case GL_COMPRESSED_TEXTURE_FORMATS: {
            GLint n = 0;
            integerState(GL_NUM_COMPRESSED_TEXTURE_FORMATS, &n);
            return std::min(n, (GLint)kMostIntegerWords);
        }
        case GL_SHADER_BINARY_FORMATS: return 0;
        default: return 1;
    }
}

// The state as integers, whichever it is.
static bool asIntegers(GLenum pname, GLint* params) {
    GLfloat f[4];
    bool fraction = false;
    if (const int n = floatState(pname, f, &fraction)) {
        for (int i = 0; i < n; ++i) params[i] = wholeOfGl(f[i], fraction);
        return true;
    }
    return integerState(pname, params);
}

void ios32_glGetIntegerv(GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetIntegerv(pname, params));
    if (params) asIntegers(pname, params);
}

// A program's log as a driver writes one: lines, each ending in a newline.
// A guest may print a failed link's log a line at a time with strchr(p, '\n')
// and step past what it finds without checking; a log of one unterminated line
// put it at address 1.
static std::string infoLogLines(const std::string& log) {
    return log.empty() || log.back() == '\n' ? log : log + "\n";
}

void ios32_glGetProgramInfoLog(GLuint program, GLsizei bufSize, GLsizei* length,
                               GLchar* infoLog) {
    FORWARD_IF_GL(glGetProgramInfoLog(program, bufSize, length, infoLog));
    auto it = S().programs.find(program);
    const std::string log = infoLogLines(it == S().programs.end() ? std::string() : it->second.log);
    GLsizei n = std::min<GLsizei>(bufSize ? bufSize - 1 : 0, (GLsizei)log.size());
    if (infoLog && bufSize > 0) {
        memcpy(infoLog, log.data(), n);
        infoLog[n] = 0;
    }
    if (length) *length = n;
}

void ios32_glGetProgramiv(GLuint program, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetProgramiv(program, pname, params));
    if (!params) return;
    auto it = S().programs.find(program);
    if (it == S().programs.end()) { setError(GL_INVALID_VALUE); *params = 0; return; }
    switch (pname) {
        case GL_LINK_STATUS: *params = it->second.linked; break;
        case GL_VALIDATE_STATUS: *params = it->second.linked; break;
        case GL_INFO_LOG_LENGTH: *params = (GLint)infoLogLines(it->second.log).size() + 1; break;
        case GL_ACTIVE_ATTRIBUTES: {
            GLint n = 0;
            for (const GlslAttribute& a : it->second.t.attributes) n += attributeIsActive(a);
            *params = n;
            break;
        }
        case GL_ACTIVE_UNIFORMS: {
            GLint n = 0;
            for (const GlslUniform& u : it->second.t.uniforms) n += uniformIsActive(u);
            *params = n;
            break;
        }
        // The buffer an app sizes before asking for the names, terminator
        // included. Answered zero, it allocated nothing and read every name
        // back empty.
        case GL_ACTIVE_UNIFORM_MAX_LENGTH: {
            GLint n = 0;
            for (const GlslUniform& u : it->second.t.uniforms)
                if (uniformIsActive(u))
                    n = std::max<GLint>(n, (GLint)reportedUniformName(u).size() + 1);
            *params = n;
            break;
        }
        case GL_ACTIVE_ATTRIBUTE_MAX_LENGTH: {
            GLint n = 0;
            for (const GlslAttribute& a : it->second.t.attributes)
                if (attributeIsActive(a)) n = std::max<GLint>(n, (GLint)a.name.size() + 1);
            *params = n;
            break;
        }
        default: *params = 0; break;
    }
}

void ios32_glGetRenderbufferParameteriv(GLenum target, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetRenderbufferParameteriv(target, pname, params));
    if (!params) return;
    State& s = S();
    auto it = s.renderbuffers.find(C().bound_rbo);
    // A renderbuffer with no storage of its own is the drawable's, and the
    // drawable's size is what the guest sizes its projection from -- this is
    // the question it asks straight after -renderbufferStorage:fromDrawable:.
    const Rbo* r = it == s.renderbuffers.end() || !it->second.tex ? nullptr : &it->second;
    switch (pname) {
        case GL_RENDERBUFFER_WIDTH: *params = r ? r->w : s.fb_w; break;
        case GL_RENDERBUFFER_HEIGHT: *params = r ? r->h : s.fb_h; break;
        case GL_RENDERBUFFER_INTERNAL_FORMAT:
            *params = r && r->depth ? GL_DEPTH_COMPONENT16 : GL_RGBA8_OES;
            break;
        default: *params = 0; break;
    }
}

void ios32_glGetShaderInfoLog(GLuint shader, GLsizei bufSize, GLsizei* length, GLchar* infoLog) {
    FORWARD_IF_GL(glGetShaderInfoLog(shader, bufSize, length, infoLog));
    if (infoLog && bufSize > 0) infoLog[0] = 0;
    if (length) *length = 0;
}

void ios32_glGetShaderSource(GLuint shader, GLsizei bufSize, GLsizei* length, GLchar* source) {
    FORWARD_IF_GL(glGetShaderSource(shader, bufSize, length, source));
    auto it = S().shaders.find(shader);
    copyString(it == S().shaders.end() ? std::string() : it->second.src, bufSize, length,
               source);
}

void ios32_glGetShaderiv(GLuint shader, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetShaderiv(shader, pname, params));
    if (!params) return;
    // Compilation is deferred to the link, so a shader on its own is always
    // reported as having compiled; a real failure surfaces there.
    switch (pname) {
        case GL_COMPILE_STATUS: *params = GL_TRUE; break;
        case GL_INFO_LOG_LENGTH: *params = 1; break;
        case GL_SHADER_SOURCE_LENGTH: {
            auto it = S().shaders.find(shader);
            *params = it == S().shaders.end() ? 0 : (GLint)it->second.src.size() + 1;
            break;
        }
        default: *params = 0; break;
    }
}

// What a shader's precisions hold, as the iPhone's GPU said it: an SGX543
// under iOS 9 answers {0,0} and 8 bits for lowp float, {15,15} and 10 bits
// for mediump -- the half float it computes in -- {127,127} and 23 bits for
// highp, and {23,23} for every integer, whichever stage is asked.
//
// The translation to Metal drops `precision` declarations entirely -- see the
// `precision mediump float;` case in glsl_msl, which carries nothing over --
// so every float here is a `float`, and this backend answered IEEE single
// precision for all three. An engine that reads these numbers to choose
// between its shaders chose, on the phone it was written for, by the SGX's;
// told the same, it chooses the same, and a float computed wider than the
// answer says costs no picture. What a guest asks most -- whether highp is
// there in a fragment shader, a precision of zero meaning no -- is the same
// either way. The GL backend forwards and gets whatever its driver says.
void ios32_glGetShaderPrecisionFormat(GLenum shadertype, GLenum precisiontype,
                                      GLint* range, GLint* precision) {
    FORWARD_IF_GL(glGetShaderPrecisionFormat(shadertype, precisiontype, range,
                                             precision));
    (void)shadertype;
    GLint lo = 127, hi = 127, bits = 23;
    switch (precisiontype) {
        case GL_LOW_FLOAT:
            lo = hi = 0;
            bits = 8;
            break;
        case GL_MEDIUM_FLOAT:
            lo = hi = 15;
            bits = 10;
            break;
        case GL_LOW_INT:
        case GL_MEDIUM_INT:
        case GL_HIGH_INT:
            lo = hi = 23;
            bits = 0;
            break;
        default:
            break;
    }
    if (range) {
        range[0] = lo;
        range[1] = hi;
    }
    if (precision) *precision = bits;
}

const GLubyte* ios32_glGetString(GLenum name) {
    // The version as an ES 1.1 context spells it, for a guest that asked for
    // one -- on either backend, since both make it ES 2.0 underneath. An engine
    // of that era reads the number back and refuses anything but 1.x: one
    // checks getGLVersion() for 1.0 or 1.1 before it will make its ES 1.1
    // driver; told 2.0 it made none, and the guest's first frame asked a
    // texture manager that was never created for a texture.
    if (name == GL_VERSION || name == GL_EXTENSIONS || name == GL_SHADING_LANGUAGE_VERSION) {
        const bool es1 = guestContextIsES1();
        // ES 1.1 has no shading language, and its name is not one of its
        // strings: the device answered NULL and GL_INVALID_ENUM. Answered
        // here on either backend, because both make the context ES 2.0
        // underneath and the driver under the GL one would name its GLSL.
        if (es1 && name == GL_SHADING_LANGUAGE_VERSION) {
            if (S().active) setError(GL_INVALID_ENUM);
            return nullptr;
        }
        if (es1 && name == GL_VERSION)
            return (const GLubyte*)(S().active ? "OpenGL ES-CM 1.1 ios32/Metal"
                                               : "OpenGL ES-CM 1.1 ios32");
        // And the list as an ES 1.1 context gives it, with the extension only
        // ES 1.1 has that the fixed-function bridge answers: the matrix
        // palette. PowerVR's SDK fills its table of extension entry points only
        // for the names it finds in this list -- on iOS each entry is the plain
        // symbol, taken or left null by the name -- and an engine on it
        // enabled GL_MATRIX_PALETTE_OES and called the table's
        // glMatrixIndexPointerOES, which was null: every frame of its scene
        // jumped to 0 and the screen before it stayed up for good. The
        // device's ES 1.1 list named it; an ES 2.0 one does not.
        //
        // And framebuffer objects, which ES 1.1 had only as an extension and
        // ES 2.0 has in the core, so only the ES 1.1 list names them. Every OES
        // entry point is answered as the core one (see the OES suffix in the
        // GLES bridge), but an engine that looks for the name before making a
        // render target made none: a guest's glow pass was given a null
        // target and faulted writing into it on its first frame.
        //
        // On Metal the list is the device's ES 1.1 list, less what is not
        // answered, made with the ES 2.0 one (see metalGlEnable); what is
        // below is the GL backend's, made from its driver's ES 2.0 list.
        if (es1 && name == GL_EXTENSIONS && S().active)
            return (const GLubyte*)S().es1_extensions_string.c_str();
        if (es1 && name == GL_EXTENSIONS) {
            const char* base = (const char*)glGetString(GL_EXTENSIONS);
            std::string want = base ? base : "";
            if (!want.empty() && want.back() != ' ') want += ' ';
            // Less the one the ES 2.0 list has that an ES 1.1 context never
            // named: a depth texture is read by a shader, and the device's
            // ES 1.1 list did not have it.
            static const char kDepthTexture[] = "GL_OES_depth_texture ";
            for (size_t at; (at = want.find(kDepthTexture)) != std::string::npos;)
                want.erase(at, sizeof kDepthTexture - 1);
            want += "GL_OES_matrix_palette ";
            want += "GL_OES_framebuffer_object ";
            // And the mirrored wrap, core in ES 2.0 and so in no ES 2.0 list,
            // an extension in ES 1.1 that the device's list named.
            // GL_MIRRORED_REPEAT is a wrap this takes on either context (see
            // wrapMode). An engine that requires the name of its video
            // card, ahead of framebuffer objects, raised its "unsupported
            // video card" error before its first frame without it.
            want += "GL_OES_texture_mirrored_repeat ";
            // Kept, so that what the guest was handed stays put; rebuilt only
            // when the list under it says something else.
            static std::string es1_extensions;
            if (es1_extensions != want) es1_extensions = want;
            return (const GLubyte*)es1_extensions.c_str();
        }
    }
    FORWARD_IF_GL_R(glGetString(name));
    State& s = S();
    switch (name) {
        case GL_VERSION: return (const GLubyte*)s.version_string.c_str();
        case GL_RENDERER: return (const GLubyte*)s.renderer_string.c_str();
        case GL_VENDOR: return (const GLubyte*)s.vendor_string.c_str();
        case GL_EXTENSIONS: return (const GLubyte*)s.extensions_string.c_str();
        case GL_SHADING_LANGUAGE_VERSION: return (const GLubyte*)"OpenGL ES GLSL ES 1.00";
        // A name that is none of the five: NULL and GL_INVALID_ENUM, as a
        // driver answers it, where an empty string was a string the guest
        // could not tell from an answer.
        default:
            setError(GL_INVALID_ENUM);
            return nullptr;
    }
}

void ios32_glGetTexParameteriv(GLenum target, GLenum pname, GLint* params) {
    FORWARD_IF_GL(glGetTexParameteriv(target, pname, params));
    if (!params) return;
    Tex* t = boundTexture(target);
    if (!t) { *params = 0; return; }
    switch (pname) {
        case GL_TEXTURE_MIN_FILTER: *params = (GLint)t->minf; break;
        case GL_TEXTURE_MAG_FILTER: *params = (GLint)t->magf; break;
        case GL_TEXTURE_WRAP_S: *params = (GLint)t->wraps; break;
        case GL_TEXTURE_WRAP_T: *params = (GLint)t->wrapt; break;
        case 0x813D: *params = t->max_level_param; break;  // GL_TEXTURE_MAX_LEVEL_APPLE
        case 0x84FE: *params = (GLint)t->max_anisotropy; break;  // GL_TEXTURE_MAX_ANISOTROPY_EXT
        case 0x912F: *params = t->storage_levels ? 1 : 0; break;  // GL_TEXTURE_IMMUTABLE_FORMAT_EXT
        default: *params = 0; break;
    }
}

// "[2]" and nothing else, as the end of an array's name.
static bool subscript(std::string_view s, int* element) {
    if (s.size() < 3 || s.size() > 8 || s.front() != '[' || s.back() != ']') return false;
    int n = 0;
    for (const char c : s.substr(1, s.size() - 2)) {
        if (c < '0' || c > '9') return false;
        n = n * 10 + (c - '0');
    }
    *element = n;
    return true;
}

GLint ios32_glGetUniformLocation(GLuint program, const GLchar* name) {
    FORWARD_IF_GL_R(glGetUniformLocation(program, name));
    auto it = S().programs.find(program);
    if (it == S().programs.end() || !name || !it->second.linked) return -1;
    Prog& p = it->second;

    // An array answers to `foo`, to `foo[0]` and to `foo[2]` for a later
    // element, as far as it is listed; anything else to its own name and to
    // no other: the device answered -1 for `foo[0]` of a vec4 foo. A member
    // of an array of structs has the element in its name, `light[1].colour`,
    // and `light.colour` is no name of anything.
    const std::string_view want = name;
    for (size_t i = 0; i < p.t.uniforms.size(); ++i) {
        const GlslUniform& u = p.t.uniforms[i];
        if (want.substr(0, u.name.size()) != u.name) continue;
        const std::string_view rest = want.substr(u.name.size());
        int element = 0;
        if (!rest.empty()) {
            if (!u.is_array || !subscript(rest, &element)) continue;
        }
        if (element >= u.listed) return -1;
        for (size_t l = 0; l < p.locs.size(); ++l)
            if (p.locs[l].uniform == (int)i && p.locs[l].element == element) return (GLint)l;
        return -1;
    }
    return -1;
}
