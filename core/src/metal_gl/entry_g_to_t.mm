// Part of core/src/metal_gl.mm: the entry points, glGetUniformiv to glTexSubImage2D.
static bool uniformValue(GLuint program, GLint location, float* out, int* n);

void ios32_glGetUniformiv(GLuint program, GLint location, GLint* params) {
    FORWARD_IF_GL(glGetUniformiv(program, location, params));
    float v[16];
    int n = 0;
    if (!params || !uniformValue(program, location, v, &n)) return;
    for (int i = 0; i < n; ++i) params[i] = (GLint)v[i];
}

void ios32_glHint(GLenum target, GLenum mode) {
    FORWARD_IF_GL(glHint(target, mode));
    // A hint is advice about a quality-for-speed trade that a driver is free to
    // decline, and this one declines all of them: none of the ES 2.0 hint
    // targets names anything the Metal path has a choice about. What is set is
    // kept to be read back -- GL_DONT_CARE until then, where it read 0 -- and
    // what is no hint, or no mode, is GL_INVALID_ENUM.
    if (mode != GL_FASTEST && mode != GL_NICEST && mode != GL_DONT_CARE) {
        setError(GL_INVALID_ENUM);
        return;
    }
    switch (target) {
        case GL_GENERATE_MIPMAP_HINT: C().hint_mipmap = mode; break;
        case GL_FRAGMENT_SHADER_DERIVATIVE_HINT_OES:
            if (taken(contextAPI() != 1)) C().hint_derivative = mode;
            break;
        default: setError(GL_INVALID_ENUM); break;
    }
}

GLboolean ios32_glIsEnabled(GLenum cap) {
    FORWARD_IF_GL_R(glIsEnabled(cap));
    switch (cap) {
        case GL_BLEND: return C().blend.on;
        case GL_DEPTH_TEST: return C().depth_key.test;
        case GL_STENCIL_TEST: return C().depth_key.stencil;
        case GL_SCISSOR_TEST: return C().scissor_on;
        case GL_CULL_FACE: return C().cull_on;
        case GL_POLYGON_OFFSET_FILL: return C().polygon_offset_on;
        case GL_RASTERIZER_DISCARD: return C().rasterizer_discard;
        case GL_DITHER: return C().dither;
        case GL_SAMPLE_ALPHA_TO_COVERAGE: return C().alpha_to_coverage;
        case GL_SAMPLE_COVERAGE: return C().coverage_on;
        default: return GL_FALSE;
    }
}

GLboolean ios32_glIsProgram(GLuint program) {
    FORWARD_IF_GL_R(glIsProgram(program));
    return S().programs.count(program) ? GL_TRUE : GL_FALSE;
}

// A name glGenTextures handed out is not yet a texture. GL makes it one at the
// first glBindTexture and not before, and the driver's glIsTexture says so. A
// loader thread may upload an image only into a name glIsTexture says is not a
// texture yet -- the names made on the main thread and first bound by the
// upload -- and with every reserved name answered as one it uploaded nothing,
// and every draw sampled opaque black.
GLboolean ios32_glIsTexture(GLuint texture) {
    FORWARD_IF_GL_R(glIsTexture(texture));
    auto it = S().textures.find(texture);
    return it != S().textures.end() && (it->second.bound || it->second.tex) ? GL_TRUE
                                                                             : GL_FALSE;
}

// A width a line is drawn at, which here is always one pixel: Metal draws no
// other (see pointAndLineRange). What was set is kept to be read back, and a
// width of zero or less is no width: GL_INVALID_VALUE, as on the device.
void ios32_glLineWidth(GLfloat width) {
    FORWARD_IF_GL(glLineWidth(width));
    if (width > 0.0f) C().line_width = width;
    else setError(GL_INVALID_VALUE);
}

void ios32_glLinkProgram(GLuint program) {
    FORWARD_IF_GL(glLinkProgram(program));
    auto it = S().programs.find(program);
    if (it == S().programs.end()) { setError(GL_INVALID_VALUE); return; }
    // Relinking invalidates every pipeline built from the old functions.
    for (auto p = S().pipelines.begin(); p != S().pipelines.end();) {
        if (p->first.program == program) {
            [p->second release];
            p = S().pipelines.erase(p);
        } else {
            ++p;
        }
    }
    linkProgram(it->second);
}

// The two alignments ES 2.0 has, each one of 1, 2, 4 or 8. Anything else is
// refused as the device refused it -- GL_INVALID_VALUE for a three, and
// GL_INVALID_ENUM for a name that is not an alignment -- and the alignment
// stays what it was: taken at its word, a three put every row of the next
// upload a byte or two from where the guest's rows were.
void ios32_glPixelStorei(GLenum pname, GLint param) {
    FORWARD_IF_GL(glPixelStorei(pname, param));
    if (pname != GL_UNPACK_ALIGNMENT && pname != GL_PACK_ALIGNMENT) {
        setError(GL_INVALID_ENUM);
        return;
    }
    if (param != 1 && param != 2 && param != 4 && param != 8) {
        setError(GL_INVALID_VALUE);
        return;
    }
    (pname == GL_UNPACK_ALIGNMENT ? C().unpack_alignment : C().pack_alignment) = param;
}

void ios32_glPolygonOffset(GLfloat factor, GLfloat units) {
    FORWARD_IF_GL(glPolygonOffset(factor, units));
    C().polygon_offset_factor = factor;
    C().polygon_offset_units = units;
}

void ios32_glReadPixels(GLint x, GLint y, GLsizei width, GLsizei height, GLenum format,
                        GLenum type, void* pixels) {
    FORWARD_IF_GL(glReadPixels(x, y, width, height, format, type, pixels));
    LocalPool pool;
    if (!pixels || width <= 0 || height <= 0) return;
    // RGBA and GL_UNSIGNED_BYTE, and the pair GL_IMPLEMENTATION_COLOR_READ_*
    // names, which is the same pair: anything else is GL_INVALID_ENUM and
    // nothing written, as the device answered RGB, BGRA and RGBA 4-4-4-4.
    // It was nothing written and no error, which a guest that reads back
    // in another format and checks finds out only from the bytes.
    if (format != GL_RGBA || type != GL_UNSIGNED_BYTE) {
        once("glReadPixels only reads RGBA8");
        setError(GL_INVALID_ENUM);
        return;
    }
    // A clear still owed is part of what is being read, so it is made to happen
    // first -- see performPendingClear. Without this a guest that clears and
    // reads back, and never presents, gets an attachment nobody wrote.
    performPendingClear();
    // From the read binding, where a guest has set it apart from the draw
    // one: the draw target's own work is flushed first, so that nothing owed
    // to it is run against the other, and both are put back after.
    struct FromReadBinding {
        GLuint draw;
        bool apart;
        FromReadBinding() : draw(C().bound_fbo), apart(C().read_fbo != C().bound_fbo) {
            if (!apart) return;
            endEncoder();
            C().bound_fbo = C().read_fbo;
            resolveTarget();
        }
        ~FromReadBinding() {
            if (!apart) return;
            C().bound_fbo = draw;
            resolveTarget();
        }
    } from_read;
    // Everything queued has to have run before what was drawn can be read back.
    flushCommands();
    id<MTLTexture> src = readTarget();
    // Bounded, like the texture uploads beside it. A readback is rare and
    // expensive, and the first few are the whole of the evidence about a guest
    // that hands its pixels to something that is not GL -- one reads its camera
    // frame out of GPUImage's framebuffer and gives the bytes to an AR engine,
    // and "the engine sees the same frame every time" and "the engine is never
    // given a frame at all" look identical from anywhere else.
    static uint64_t reads = 0;
    // The first few, and then a sample: what a guest reading a frame at a time
    // needs answered is not "did one arrive" but "is this one different from
    // the last", and that takes two lines far enough apart to be two frames.
    const bool say = ++reads <= 4 || reads % 120 == 0;
    if (say) {
        // The texture's address is the point of this line as much as the size
        // is: it is what the pass census prints too, so the two together say
        // whether what is being read is what was drawn into. See the pass line
        // in ensureEncoder.
        NSLog(@"ios32: metal: glReadPixels #%llu %dx%d at %d,%d from %s"
              @" (fbo %u, tex %p, target %dx%d, guest %#x, context %p, %llu "
              @"offscreen draws so far)",
              (unsigned long long)reads, width, height, x, y,
              !src ? "nothing, so zeroes"
                   : (S().rt_default ? "the drawable" : "a texture attachment"),
              C().bound_fbo, (void*)src, S().rt_w, S().rt_h, guestKey(),
              contextKey(), (unsigned long long)S().offscreen_draws);
    }
    if (!src) { memset(pixels, 0, (size_t)width * height * 4); return; }
    // The drawable stores blue first; a texture drawn into stores red first,
    // which is the order asked for.
    const bool swap = src.pixelFormat == MTLPixelFormatBGRA8Unorm;
    const int sh = (int)src.height, sw = (int)src.width;
    uint8_t* out = (uint8_t*)pixels;
    // GL hands back rows from the bottom of the framebuffer. The drawable
    // stores them the other way up, so reading it walks from the far end; a
    // texture attachment is already in GL's order -- see the viewport, which
    // mirrors the mapping for exactly that reason -- so reading it is direct.
    const bool bottom_up = S().rt_top_down;
    // The whole rectangle in one call where the rectangle is inside the
    // texture, which is every readback an app actually makes.
    //
    // -[MTLTexture getBytes:] is a call into the driver, and this asked for one
    // row at a time: a 640x480 readback was four hundred and eighty of them.
    // A guest that runs a camera filter chain into a texture and hands the
    // bytes on does exactly that readback on every camera frame, and at
    // twenty-nine frames a second that is fourteen thousand driver calls a
    // second to move thirty-seven megabytes. Read once into a staging buffer
    // and turn the rows over in memory instead: the same bytes, one call, and
    // the flip and the channel swap are a pass over memory that was being done
    // anyway.
    //
    // The row loop is kept for the case it was written for -- a rectangle that
    // hangs off the edge of the texture, where the rows outside have to read as
    // zero and Metal will not be asked for them at all.
    const bool inside = x >= 0 && y >= 0 && x + width <= sw && y + height <= sh;
    if (inside) {
        std::vector<uint8_t> all((size_t)width * height * 4);
        // Bottom-up reads the same block; which row of it is which is decided
        // below, not by asking Metal for them in a different order.
        const int top = bottom_up ? sh - (y + height) : y;
        // Through ios32/metal_texture_read.h, which reads a texture the CPU
        // does not share -- every one on the simulator -- by a blit, and
        // widens a one- or two-channel target; see readTargetRegion.
        readTargetRegion(src, MTLRegionMake2D(x, top, width, height), all.data());
        for (GLsizei r = 0; r < height; ++r) {
            const uint8_t* in = all.data() +
                                (size_t)(bottom_up ? height - 1 - r : r) * width * 4;
            uint8_t* o = out + (size_t)r * width * 4;
            if (!swap) {
                memcpy(o, in, (size_t)width * 4);
                continue;
            }
            for (GLsizei i = 0; i < width; ++i) {
                o[i * 4 + 0] = in[i * 4 + 2];
                o[i * 4 + 1] = in[i * 4 + 1];
                o[i * 4 + 2] = in[i * 4 + 0];
                o[i * 4 + 3] = in[i * 4 + 3];
            }
        }
    } else {
        std::vector<uint8_t> row((size_t)width * 4);
        for (GLsizei r = 0; r < height; ++r) {
            int sy = bottom_up ? sh - (y + r) - 1 : y + r;
            uint8_t* o = out + (size_t)r * width * 4;
            if (sy < 0 || sy >= sh || x < 0 || x + width > sw) {
                memset(o, 0, (size_t)width * 4);
                continue;
            }
            readTargetRegion(src, MTLRegionMake2D(x, sy, width, 1), row.data());
            for (GLsizei i = 0; i < width; ++i) {
                o[i * 4 + 0] = row[i * 4 + (swap ? 2 : 0)];
                o[i * 4 + 1] = row[i * 4 + 1];
                o[i * 4 + 2] = row[i * 4 + (swap ? 0 : 2)];
                o[i * 4 + 3] = row[i * 4 + 3];
            }
        }
    }
    // What came back, hashed. This is the only thing that answers "is this
    // frame the one before it" from here, and two of these lines far enough
    // apart is the whole of that answer.
    //
    // A hash and not a sum: a sum is the same however the picture is arranged,
    // so a moving band over a fixed field -- which is exactly what the
    // stand-in camera draws -- adds up to the same number in every frame. The
    // first pair of these lines said "identical" about two frames that were
    // not, which is the one answer a diagnostic must not give.
    if (say) {
        uint64_t hash = 1469598103934665603ull;  // FNV-1a
        for (size_t i = 0; i < (size_t)width * height * 4; ++i) {
            hash = (hash ^ out[i]) * 1099511628211ull;
        }
        // And how much of it is lit, which the hash cannot say. Two readbacks
        // with different hashes are two different pictures and nothing more:
        // "a real scene that never changes" and "black with four pixels of
        // noise in it" are both that, and they are different faults with
        // different causes. A filter chain that comes back with two hashes over
        // a hundred seconds of a live camera could be either, and from the hash
        // alone there is no way to tell which. Counted over the whole readback,
        // and paid only on the frames this line is printed for.
        long lit = 0;
        double sr = 0, sg = 0, sb = 0;
        const size_t px = (size_t)width * height;
        for (size_t i = 0; i < px; ++i) {
            sr += out[i * 4 + 0]; sg += out[i * 4 + 1]; sb += out[i * 4 + 2];
            if (out[i * 4] > 8 || out[i * 4 + 1] > 8 || out[i * 4 + 2] > 8) ++lit;
        }
        NSLog(@"ios32: metal:   #%llu hash %016llx, first %02x%02x%02x%02x, "
              @"lit %.1f%% mean rgb %.0f %.0f %.0f",
              (unsigned long long)reads, (unsigned long long)hash, out[0], out[1],
              out[2], out[3], px ? 100.0 * lit / px : 0.0,
              px ? sr / px : 0.0, px ? sg / px : 0.0, px ? sb / px : 0.0);
    }
}

// Set while the APPLE multisample storage below is being made: its colour is
// in the drawable's format rather than every renderbuffer's, so that the
// resolve into the drawable is one blit.
static bool g_storage_like_drawable = false;

void ios32_glRenderbufferStorage(GLenum target, GLenum internalformat, GLsizei width,
                                 GLsizei height) {
    FORWARD_IF_GL(glRenderbufferStorage(target, internalformat, width, height));
    State& s = S();
    if (!C().bound_rbo || width <= 0 || height <= 0) return;
    if (!imageSizeAllowed(width, height)) return;
    bool depth = internalformat == GL_DEPTH_COMPONENT16 ||
                 internalformat == GL_DEPTH_COMPONENT24_OES ||
                 internalformat == GL_DEPTH_COMPONENT32_OES ||
                 internalformat == GL_DEPTH24_STENCIL8_OES ||
                 internalformat == GL_STENCIL_INDEX8;
    Rbo& r = s.renderbuffers[C().bound_rbo];
    // Depth storage asked of the renderbuffer that is the drawable's colour.
    // A guest can bind its colour renderbuffer, give it the layer, and then ask
    // for GL_DEPTH_COMPONENT16 without binding its depth one -- the template's
    // line left out. Taken at its word the colour attachment became a depth
    // texture, and Metal's validator aborted the launcher on the first draw
    // into it. The drawable's storage is left as it is and the call refused, as
    // a renderbuffer EAGL owns was.
    //
    // And colour storage asked of it, which is refused the same way. A view
    // may give its colour renderbuffer the layer and, with it still bound, ask
    // for GL_RGB8 at the size it wants -- at every resize. Taken at its word
    // the renderbuffer stopped standing for the drawable and became a texture
    // nobody shows: every frame was drawn offscreen and the screen presented
    // empty. A shipped runner does this and drew on its devices, so the
    // drawable was kept there. IOS32_DRAWABLE_STORAGE=0 lets a colour format
    // replace the drawable again.
    static const bool colour_replaces = [] {
        const char* v = getenv("IOS32_DRAWABLE_STORAGE");
        return v && v[0] == '0' && !v[1];
    }();
    if (r.drawable && (depth || !colour_replaces)) {
        once(depth ? "depth storage asked of the drawable's colour renderbuffer is refused"
                   : "colour storage asked of the renderbuffer that holds a drawable's is "
                     "refused, and the drawable kept");
        setError(GL_INVALID_OPERATION);
        return;
    }
    // EXT_texture_rg's two are the exceptions to the one colour format below:
    // what is drawn into them keeps one and two channels, and is read back as
    // (r, 0, 0, 1) and (r, g, 0, 1).
    // And EXT_sRGB's, whose colour is encoded as it is drawn in.
    const MTLPixelFormat colour_fmt =
        internalformat == GL_R8_EXT             ? MTLPixelFormatR8Unorm
        : internalformat == GL_RG8_EXT          ? MTLPixelFormatRG8Unorm
        : internalformat == GL_SRGB8_ALPHA8_EXT ? MTLPixelFormatRGBA8Unorm_sRGB
        : (g_storage_like_drawable && s.layer ? s.layer.pixelFormat : MTLPixelFormatRGBA8Unorm);
    r.internal = internalformat;
    if (r.tex && r.w == width && r.h == height && r.depth == depth &&
        (depth || r.tex.pixelFormat == colour_fmt))
        return;
    [r.tex release];
    r.w = width;
    r.h = height;
    r.depth = depth;
    // Storage of its own is the opposite of the drawable's: whatever this
    // renderbuffer stood for before, from here it stands for a texture.
    r.drawable = false;
    r.top_down = false;
    if (depth) {
        r.tex = makeDepth(width, height);  // owned outright; released once, above
    } else {
        // One colour format for all of them. The precision a guest asks for in
        // a renderbuffer is a memory bargain on hardware that has to make it,
        // and honouring it here would multiply the pipelines without changing
        // a pixel that anybody can see.
        LocalPool pool;
        MTLTextureDescriptor* d =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:colour_fmt
                                                               width:width
                                                              height:height
                                                           mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        r.tex = [s.device newTextureWithDescriptor:d];  // owned outright
    }
    resolveTarget();
}

// GL_APPLE_framebuffer_multisample, which ES 2.0 apps of this age used for
// anti-aliasing: a framebuffer of multisampled renderbuffers drawn into, then
// resolved into the one whose colour is the drawable, then presented.
//
// Metal here has no multisampling, so the storage is one sample -- in the
// drawable's format, so the resolve into the drawable's framebuffer is a
// straight blit (into a texture of the guest's it is drawn; see the resolve
// below). The resolve had been
// left as nothing on the grounds that with one sample there is nothing to
// resolve, which forgot that the two framebuffers are two: a guest that draws
// every frame into the multisampled one presented a drawable nothing was ever
// copied into -- hundreds of frames and thousands of draws of black.
void ios32_glRenderbufferStorageMultisampleAPPLE(GLenum target, GLsizei samples,
                                                 GLenum internalformat, GLsizei width,
                                                 GLsizei height) {
    (void)samples;
    FORWARD_IF_GL(glRenderbufferStorage(target, internalformat, width, height));
    once("multisampled renderbuffers are given storage for one sample");
    g_storage_like_drawable = true;
    ios32_glRenderbufferStorage(target, internalformat, width, height);
    g_storage_like_drawable = false;
    // The drawable's way up as well as its format, so that what the resolve
    // copies is the right way up when it lands. Drawn into in GL's order it
    // reached the screen upside down.
    if (C().bound_rbo) {
        S().renderbuffers[C().bound_rbo].top_down = true;
        resolveTarget();
    }
}

// GL_EXT_discard_framebuffer: a promise that the named attachments will not be
// read again, which lets a tiler skip writing them back out. It is a hint.
// Keeping the contents is one of the things the extension lets a driver do,
// and this path settles its own store actions when it builds a render pass, so
// there is nothing to pass on -- but the call is checked as the extension
// checks it, because the list names it (see extensions_string) and a guest
// that asks glGetError after it is owed the device's answer: GL_INVALID_ENUM
// for a target that is no framebuffer binding or an attachment that is not
// one, GL_INVALID_VALUE for a negative count, and nothing for the rest.
//
// The read and the draw binding are targets as well as GL_FRAMEBUFFER: an app
// that resolves its multisampled framebuffer discards the read one's
// attachments right after. And both spellings of an attachment are taken for
// either kind of framebuffer -- GL_COLOR_EXT, GL_DEPTH_EXT and GL_STENCIL_EXT
// are the window's and the numbered ones an object's, but the layer's
// framebuffer is an object to the guest and the window's to nobody.
void ios32_glDiscardFramebufferEXT(GLenum target, GLsizei count, const GLenum* attachments) {
    FORWARD_IF_GL((void)0);
    if (target != GL_FRAMEBUFFER && target != GL_READ_FRAMEBUFFER &&
        target != GL_DRAW_FRAMEBUFFER) {
        setError(GL_INVALID_ENUM);
        return;
    }
    if (count < 0) { setError(GL_INVALID_VALUE); return; }
    for (GLsizei i = 0; attachments && i < count; ++i) {
        switch (attachments[i]) {
            case GL_COLOR_ATTACHMENT0:
            case GL_DEPTH_ATTACHMENT:
            case GL_STENCIL_ATTACHMENT:
            case 0x1800:  // GL_COLOR_EXT
            case 0x1801:  // GL_DEPTH_EXT
            case 0x1802:  // GL_STENCIL_EXT
                break;
            default:
                setError(GL_INVALID_ENUM);
                return;
        }
    }
}

// The resolve: the read framebuffer's colour, copied over the draw one's.
//
// The two are the same size or nothing is copied -- the engines that call
// this make the multisampled storage at the size of what they resolve into,
// so two sizes are a mistake somewhere and not a picture to scale. They need
// not agree in anything else. Resolved into the drawable's framebuffer, the
// multisampled colour has the drawable's format and its row order, and the
// copy is a blit. Resolved into a framebuffer whose colour is a texture of
// the guest's -- an engine that renders at a size of its own and stretches
// that onto the screen afterwards -- it is BGRA8 from the top going into
// RGBA8 in GL's order: a blit will not take two formats, and would put the
// picture in upside down if it did. That copy is drawn (copyByDraw), which
// converts the one and turns over the other. It had been refused, and the
// texture the engine then drew onto the screen was one nothing had been put
// in: black.
void ios32_glResolveMultisampleFramebufferAPPLE(void) {
    FORWARD_IF_GL((void)0);
    LocalPool pool;
    State& s = S();
    const GLuint read = C().read_fbo;
    if (read == C().bound_fbo) return;
    id<MTLTexture> src = nil;
    // Which way up the read side's rows are: a renderbuffer says, and a
    // texture attachment is always GL's order. See Rbo::top_down.
    bool src_top_down = false;
    auto f = s.framebuffers.find(read);
    if (f != s.framebuffers.end()) {
        if (f->second.color_rbo) {
            auto r = s.renderbuffers.find(f->second.color_rbo);
            if (r != s.renderbuffers.end() && !r->second.drawable) {
                src = r->second.tex;
                src_top_down = r->second.top_down;
            }
        } else if (f->second.color_tex) {
            auto tx = s.textures.find(f->second.color_tex);
            if (tx != s.textures.end()) src = tx->second.tex;
        }
    }
    if (!src) {
        once("a multisample resolve read from a framebuffer with no colour of its own");
        return;
    }
    // What the draw target was still owed goes first; the copy then covers it.
    performPendingClear();
    endEncoder();
    // A frame whichever the draw side is: the copy goes on the frame's
    // command buffer, as an offscreen pass does (see ensureEncoder), and
    // without one a copy into a texture had nothing to be put on. Into a
    // texture with no drawable to be had, a frame with none: see
    // openOffscreenFrame.
    if (!ensureFrameForTarget()) return;
    resolveTarget();
    id<MTLTexture> dst = s.rt_default ? s.drawable.texture : s.rt_color;
    const bool dst_top_down = s.rt_default || s.rt_top_down;
    if (!dst || dst.width != src.width || dst.height != src.height) {
        once("a multisample resolve between two framebuffers that differ in size");
        return;
    }
    if (dst.pixelFormat == src.pixelFormat && src_top_down == dst_top_down) {
        blitTexture(src, dst);
    } else if (!copyByDraw(src, dst, src_top_down != dst_top_down)) {
        once("a multisample resolve between two framebuffers that differ in format or row "
             "order, which could not be drawn");
        return;
    }
    if (s.rt_default) s.drawable_touched = true;
}

void ios32_glScissor(GLint x, GLint y, GLsizei width, GLsizei height) {
    FORWARD_IF_GL(glScissor(x, y, width, height));
    if (width < 0 || height < 0) { setError(GL_INVALID_VALUE); return; }
    C().scissor[0] = x;
    C().scissor[1] = y;
    C().scissor[2] = width;
    C().scissor[3] = height;
    applyViewportAndScissor();
}

void ios32_glShaderSource(GLuint shader, GLsizei count, const GLchar* const* string,
                          const GLint* length) {
    FORWARD_IF_GL(glShaderSource(shader, count, string, length));
    auto it = S().shaders.find(shader);
    if (it == S().shaders.end()) { setError(GL_INVALID_VALUE); return; }
    std::string src;
    for (GLsizei i = 0; i < count && string; ++i) {
        if (!string[i]) continue;
        if (length && length[i] >= 0) src.append(string[i], (size_t)length[i]);
        else src.append(string[i]);
    }
    it->second.src = src;
}

// Stencil state, which used to have nowhere to land: the render pass this
// backend built had a colour attachment and a depth one and no stencil buffer
// at all, and every one of these said so once and dropped what it was given.
// What that cost is a test that quietly always passes -- thirteen
// glEnable(GL_STENCIL_TEST) sites across seven apps drawing their masks over
// everything -- and the differential harness now measures it: six cases, five
// of which disagreed with the driver in exactly that direction.
//
// Giving the pass a buffer reaches as far as the note said it would. The depth
// texture carries both halves now (see makeDepth), the pipeline descriptors
// name a stencil format, and the depth-state key carries a face's worth of
// comparison and operations for each side. The reference value is the one
// piece that stays off the key: Metal sets it on the encoder, so a guest that
// changes only the reference between two draws builds no second state object.
//
// A face's reference is its own, and is what stays off the key for both.
//
// A face argument of GL_FRONT_AND_BACK is both, which is what glStencilFunc
// and glStencilOp are shorthand for -- so the separate forms are the real
// implementations and the plain ones call them.
void ios32_glStencilFuncSeparate(GLenum face, GLenum func, GLint ref, GLuint mask) {
    FORWARD_IF_GL(glStencilFuncSeparate(face, func, ref, mask));
    if (!taken(isFace(face) && isComparison(func))) return;
    if (face != GL_BACK) {
        C().depth_key.front.func = func;
        C().depth_key.front.read_mask = mask;
        C().stencil_ref = ref;
    }
    if (face != GL_FRONT) {
        C().depth_key.back.func = func;
        C().depth_key.back.read_mask = mask;
        C().stencil_ref_back = ref;
    }
}

void ios32_glStencilFunc(GLenum func, GLint ref, GLuint mask) {
    FORWARD_IF_GL(glStencilFunc(func, ref, mask));
    ios32_glStencilFuncSeparate(GL_FRONT_AND_BACK, func, ref, mask);
}

void ios32_glStencilMaskSeparate(GLenum face, GLuint mask) {
    FORWARD_IF_GL(glStencilMaskSeparate(face, mask));
    if (!taken(isFace(face))) return;
    if (face != GL_BACK) C().depth_key.front.write_mask = mask;
    if (face != GL_FRONT) C().depth_key.back.write_mask = mask;
}

void ios32_glStencilMask(GLuint mask) {
    FORWARD_IF_GL(glStencilMask(mask));
    ios32_glStencilMaskSeparate(GL_FRONT_AND_BACK, mask);
}

void ios32_glStencilOpSeparate(GLenum face, GLenum fail, GLenum zfail, GLenum zpass) {
    FORWARD_IF_GL(glStencilOpSeparate(face, fail, zfail, zpass));
    if (!taken(isFace(face) && isStencilOp(fail) && isStencilOp(zfail) && isStencilOp(zpass)))
        return;
    if (face != GL_BACK) {
        C().depth_key.front.sfail = fail;
        C().depth_key.front.zfail = zfail;
        C().depth_key.front.zpass = zpass;
    }
    if (face != GL_FRONT) {
        C().depth_key.back.sfail = fail;
        C().depth_key.back.zfail = zfail;
        C().depth_key.back.zpass = zpass;
    }
}

void ios32_glStencilOp(GLenum fail, GLenum zfail, GLenum zpass) {
    FORWARD_IF_GL(glStencilOp(fail, zfail, zpass));
    ios32_glStencilOpSeparate(GL_FRONT_AND_BACK, fail, zfail, zpass);
}

// Whether a packed type can carry a format's pixels: a 5-6-5 pixel is three
// channels and the 4-4-4-4 and 5-5-5-1 ones are four. Any other pairing is
// GL_INVALID_OPERATION in ES, as it was on the device, and there is no
// reading of the bytes that is the guest's picture. What a type can carry
// beyond that is preparePixels' to say.
static bool typeFitsFormat(GLenum format, GLenum type) {
    switch (type) {
        case GL_UNSIGNED_SHORT_5_6_5: return format == GL_RGB;
        case GL_UNSIGNED_SHORT_4_4_4_4:
        case GL_UNSIGNED_SHORT_5_5_5_1: return format == GL_RGBA;
        default: return true;
    }
}

void ios32_glTexImage2D(GLenum target, GLint level, GLint internalformat, GLsizei width,
                        GLsizei height, GLint border, GLenum format, GLenum type,
                        const void* pixels) {
    if (refusedByItsStorage(target)) return;
    // Refused before anything is noted of it: a level below zero, and a type
    // its format's pixels do not fit. Each was taken as a picture here -- a
    // level of -1 as one more call to make level zero -- and refused there.
    if (level < 0 || !typeFitsFormat(format, type)) {
        FORWARD_IF_GL(glTexImage2D(target, level, internalformat, width, height, border,
                                   format, type, pixels));
        setError(level < 0 ? GL_INVALID_VALUE : GL_INVALID_OPERATION);
        return;
    }
    noteTextureImage(target, level, width, height);
    noteTextureEnvFormat(target, level, format);
    FORWARD_IF_GL(glTexImage2D(target, level, internalformat, width, height, border, format,
                               type, pixels));
    LocalPool pool;
    State& s = S();
    Tex* t = boundTexture(target);
    if (!t) { setError(GL_INVALID_OPERATION); return; }
    if (width <= 0 || height <= 0) return;
    if (!imageSizeAllowed(width, height)) return;
    // A cube map's faces are one texture with six slices, so a face upload
    // names a slice and never reallocates unless the shape itself changed --
    // see the reallocation test below, which asks the *texture* whether it
    // already has the right one rather than asking this face.
    const bool cube = isCubeTarget(target);
    const int face = cubeFace(target);

    // GL_OES_depth_texture: a depth image, which is a texture to draw depth
    // into and then compare against -- a shadow map, made this way and attached
    // as its framebuffer's only attachment. One level and no pixels: an app of
    // this era passes NULL, and private memory could not take them from here if
    // it did not.
    if (format == GL_DEPTH_COMPONENT || format == GL_DEPTH_STENCIL_OES) {
        if (cube || level != 0) {
            once("a depth texture is one level of a 2D texture");
            setError(GL_INVALID_OPERATION);
            return;
        }
        if (pixels) once("a depth texture's initial contents are not uploaded");
        if (!t->tex || !t->depth || t->w != width || t->h != height) {
            dropDepthView(*t);
            [t->tex release];
            t->tex = makeDepthTexture(width, height);
            t->w = width;
            t->h = height;
            t->fmt = kDepthStencilFormat;
            t->base = (GLenum)format;
            t->depth = true;
            t->max_level = 0;
            t->smp_dirty = true;
            t->sampled_frame = 0;
            t->kept.clear();
        }
        if (!t->tex) setError(GL_OUT_OF_MEMORY);
        // The framebuffer it is attached to was resolved against whatever this
        // name held before.
        resolveTarget();
        return;
    }
    Upload up;
    if (!preparePixels(format, type, width, height, C().unpack_alignment,
                       (const uint8_t*)pixels, s.scratch_bytes, &up)) {
        setError(GL_INVALID_ENUM);
        return;
    }
    const MTLPixelFormat fmt = up.layout.fmt;
    // A level above zero that is none of the texture's as it was made: its own
    // level zero is still to come.
    if (level > 0 && !isALevelOf(*t, level, width, height, fmt, up.layout.base)) {
        if (!up.bytes) return;
        // The last row ends with its pixels, whatever the rows are aligned to.
        const size_t size = (size_t)up.bytes_per_row * height;
        std::vector<uint8_t> bytes(size);
        memcpy(bytes.data(), up.bytes, size - up.bytes_per_row + (size_t)up.layout.bpp * width);
        keepTheLevel(*t, {target, level, width, height, 0, fmt, up.layout.base, up.bytes_per_row,
                          std::move(bytes)});
        return;
    }
    // A texture a draw in this frame already samples must not be written in
    // place. The draws are only encoded, not run -- the command buffer is
    // committed at the present -- so a CPU write lands before every one of them
    // reads, and they all end up sampling whatever the last upload of the frame
    // put there. A guest that re-uploads a patch of its terrain in the middle
    // of the frame that draws it had the whole field come out one flat colour.
    //
    // Re-specification replaces the image entirely, so the answer is a new
    // texture rather than a stall: the encoder holds its own reference to the
    // old one until the frame it belongs to has run.
    // Never for a cube map: orphaning makes a new allocation holding this face
    // alone, and the other five would go with the old one. The five are not
    // being written, so there is nothing to order against them either -- what
    // the orphan avoids is a write racing reads of the *same* texels.
    // Nor for the end of a chain given smallest first: the levels above zero
    // are in the texture already, and writeTexture puts this one in its order.
    const bool ends_a_chain = level == 0 && t->levels_frame == s.frame_seq;
    bool orphan = !cube && !ends_a_chain && level == 0 && t->tex && sampledInFlight(*t);
    // A re-specification with no pixels behind it makes a fresh level whatever
    // else is true of it. preparePixels no longer invents a zero-filled image
    // for one -- GL leaves the contents undefined and the guest is about to
    // write them -- so the way the level stops holding the last picture is that
    // it is a different allocation. A guest sizes its movie planes this way
    // before it plays a film.
    if (level == 0 && (orphan || (!up.bytes && !cube && !ends_a_chain) || !t->tex || t->w != width ||
                       t->h != height || t->fmt != fmt || t->base != up.layout.base ||
                       t->depth)) {
        dropDepthView(*t);
        [t->tex release];
        t->depth = false;
        t->pvrtc_decoded = 0;
        // The allocation this face is about to go into holds no other face, so
        // the record of which faces have images starts again from this one.
        // noteTextureImage has already counted it, at the top of this function,
        // and would be counting it into an allocation that no longer exists.
        if (cube) {
            t->faces = 1u << face;
            t->has_image = false;
        }
        // A cube map's descriptor takes one edge rather than two, because its
        // faces are square and all six the same size. GL lets a guest say
        // otherwise face by face and then calls the texture incomplete; the
        // allocation follows whichever face arrived first, and a later face of
        // a different size re-makes it -- which is the size test above, and
        // which is also why a sized-but-empty face must not re-make it: a guest
        // can declare all six with null pixels before filling any, and taking
        // that arm six times would leave five faces in freed allocations.
        MTLTextureDescriptor* d =
            cube ? [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:fmt
                                                                         size:width
                                                                    mipmapped:YES]
                 : [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                      width:width
                                                                     height:height
                                                                  mipmapped:YES];
        d.mipmapLevelCount = mipLevels(width, height);
        // Downsampling a level into the one below it is a render pass the blit
        // encoder runs on the driver's behalf, so a texture glGenerateMipmap
        // may later be pointed at has to be usable as a target as well as a
        // source. Asking for it here rather than at that point costs nothing
        // beyond some of the driver's lossless compression, and there is no
        // way to add a usage to a texture that already exists. A swizzled
        // format is the exception and says why in usageFor.
        d.usage = usageFor(up.layout.base);
        // Only where it says something. The identity swizzle is what a
        // descriptor already has, and leaving the field alone for the ordinary
        // four-channel case keeps every texture the apps had before this exactly
        // the descriptor they had before this -- which matters because a swizzle
        // on a render target is a combination nothing here can try until a
        // device does, and usageFor is the other half of keeping the two apart.
        if (up.layout.base != GL_RGBA && up.layout.base != GL_RED_EXT &&
            up.layout.base != GL_RG_EXT && s.swizzle) d.swizzle = swizzleFor(up.layout.base);
        // Owned outright rather than retained twice: the release above is the
        // only one, and a texture orphaned every frame the way the one below is
        // would otherwise leak its whole image each time.
        t->tex = [s.device newTextureWithDescriptor:d];
        t->w = width;
        t->h = height;
        t->fmt = fmt;
        t->base = up.layout.base;
        t->max_level = 0;
        t->levels_frame = ~0ull;
        t->smp_dirty = true;
        t->sampled_frame = 0;
    }
    if (!t->tex) { setError(GL_OUT_OF_MEMORY); return; }
    if (level == 0) {
        ++s.stats.tex_uploads;
        giveTheKeptLevels(*t);
    }
    if (!up.bytes) return;  // sized and left undefined; see preparePixels
    // What went in, on the same terms as what comes back out of glReadPixels:
    // the same hash and the same lit fraction, so the two lines can be read
    // against each other. A filter chain whose output is black is either being
    // fed black or drawing black, and those are different faults with nothing
    // in common; when the output goes black, from the readback alone there is
    // no way to say which side of the draw it happened on. The first few and
    // then a sample, like every other census here, and the bytes are already in
    // hand.
    if (level == 0) {
        const uint64_t n = s.stats.tex_uploads;
        // IOS32_UPLOADHASH=1 hashes every one of them. The sample below is
        // enough to see a filter chain go black; it is not enough to compare
        // two runs of the same app, where the uploads that matter are the ones
        // after the fourth.
        static const bool all = getenv("IOS32_UPLOADHASH") != nullptr;
        if (all || n <= 4 || n % 240 == 0) {
            uint64_t hash = 1469598103934665603ull;  // FNV-1a
            long lit = 0;
            const uint8_t* b = static_cast<const uint8_t*>(up.bytes);
            const size_t px = (size_t)width * height;
            const size_t stride = (size_t)up.layout.bpp;
            for (size_t i = 0; i < px * stride; ++i) hash = (hash ^ b[i]) * 1099511628211ull;
            if (stride >= 3) {
                for (size_t i = 0; i < px; ++i) {
                    if (b[i * stride] > 8 || b[i * stride + 1] > 8 ||
                        b[i * stride + 2] > 8) {
                        ++lit;
                    }
                }
            }
            NSLog(@"ios32: metal: upload #%llu tex %u %dx%d fmt %#x hash "
                  @"%016llx, lit %.1f%%",
                  (unsigned long long)n,
                  target == GL_TEXTURE_CUBE_MAP ? C().unit_cube[0] : C().unit_texture[0],
                  width, height,
                  (unsigned)up.layout.base, (unsigned long long)hash,
                  px ? 100.0 * lit / px : 0.0);
        }
    }
    writeTexture(*t, level, 0, 0, width, height, up.bytes, up.bytes_per_row, face);
    if (level > 0) noteALevel(*t, target, level);
}

void ios32_glTexParameterf(GLenum target, GLenum pname, GLfloat param) {
    FORWARD_IF_GL(glTexParameterf(target, pname, param));
    // The anisotropy is a float, and one below 1 is GL_INVALID_VALUE; the
    // sampler takes up to the 2 the limit says (see samplerFor).
    if (pname == 0x84FE) {  // GL_TEXTURE_MAX_ANISOTROPY_EXT
        Tex* t = boundTexture(target);
        if (!t) return;
        if (!(param >= 1.0f)) { setError(GL_INVALID_VALUE); return; }
        t->max_anisotropy = param;
        t->smp_dirty = true;
        return;
    }
    ios32_glTexParameteri(target, pname, (GLint)param);
}

// The texture parameters some context of an iPhone took, whether or not this
// side does anything with them: ES 1.1's automatic mipmaps, the anisotropy
// and LOD bias extensions, APPLE_texture_max_level, the shadow comparison,
// and ES 3.0's. A name outside them is GL_INVALID_ENUM, as the device answered
// 0x1234; one inside them that is not stored here is accepted and dropped, as
// it was.
static bool textureParameterNamed(GLenum pname) {
    switch (pname) {
        case 0x8191:  // GL_GENERATE_MIPMAP
        case 0x84FE:  // GL_TEXTURE_MAX_ANISOTROPY_EXT
        case 0x8501:  // GL_TEXTURE_LOD_BIAS_EXT
        case 0x8072:  // GL_TEXTURE_WRAP_R
        case 0x813A: case 0x813B:  // GL_TEXTURE_MIN_LOD, GL_TEXTURE_MAX_LOD
        case 0x813C: case 0x813D:  // GL_TEXTURE_BASE_LEVEL, GL_TEXTURE_MAX_LEVEL
        case 0x884C: case 0x884D:  // GL_TEXTURE_COMPARE_MODE, _FUNC
        case 0x8E42: case 0x8E43: case 0x8E44: case 0x8E45:  // GL_TEXTURE_SWIZZLE_R..A
        case 0x8B9D:  // GL_TEXTURE_CROP_RECT_OES
            return true;
        default:
            return false;
    }
}

void ios32_glTexParameteri(GLenum target, GLenum pname, GLint param) {
    FORWARD_IF_GL(glTexParameteri(target, pname, param));
    Tex* t = boundTexture(target);
    if (!t) return;
    // A filter that is not one is GL_INVALID_ENUM and changes nothing, as the
    // device answered GL_CLAMP_TO_EDGE given as a minifying filter. The wraps
    // are taken as they come: see wrapMode for what it makes of one that is
    // not ES's.
    const bool mag_ok = param == GL_NEAREST || param == GL_LINEAR;
    const bool min_ok = mag_ok || param == GL_NEAREST_MIPMAP_NEAREST ||
                        param == GL_LINEAR_MIPMAP_NEAREST || param == GL_NEAREST_MIPMAP_LINEAR ||
                        param == GL_LINEAR_MIPMAP_LINEAR;
    switch (pname) {
        case GL_TEXTURE_MIN_FILTER:
            if (!min_ok) { setError(GL_INVALID_ENUM); return; }
            t->minf = (GLenum)param;
            break;
        case GL_TEXTURE_MAG_FILTER:
            if (!mag_ok) { setError(GL_INVALID_ENUM); return; }
            t->magf = (GLenum)param;
            break;
        case GL_TEXTURE_WRAP_S: t->wraps = (GLenum)param; break;
        case GL_TEXTURE_WRAP_T: t->wrapt = (GLenum)param; break;
        // APPLE_texture_max_level: the last level a mipmapped filter reads,
        // which a guest sets to stop at the levels it has. A negative one is
        // GL_INVALID_VALUE, as ES 3.0's GL_TEXTURE_MAX_LEVEL is.
        case 0x813D:  // GL_TEXTURE_MAX_LEVEL_APPLE
            if (param < 0) { setError(GL_INVALID_VALUE); return; }
            t->max_level_param = param;
            break;
        case 0x84FE:  // GL_TEXTURE_MAX_ANISOTROPY_EXT, given as an integer
            if (param < 1) { setError(GL_INVALID_VALUE); return; }
            t->max_anisotropy = (GLfloat)param;
            break;
        default:
            if (!textureParameterNamed(pname)) setError(GL_INVALID_ENUM);
            return;
    }
    t->smp_dirty = true;
}

// Every ES 2.0 texture parameter is a single value, so the vector forms are the
// scalar ones reading their first element. They had no redirect either, and
// went to OpenGL ES with no context current; see ios32_glUniform2f.
void ios32_glTexParameterfv(GLenum target, GLenum pname, const GLfloat* params) {
    FORWARD_IF_GL(glTexParameterfv(target, pname, params));
    if (params) ios32_glTexParameterf(target, pname, params[0]);
}

void ios32_glTexParameteriv(GLenum target, GLenum pname, const GLint* params) {
    FORWARD_IF_GL(glTexParameteriv(target, pname, params));
    if (params) ios32_glTexParameteri(target, pname, params[0]);
}

void ios32_glTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset,
                           GLsizei width, GLsizei height, GLenum format, GLenum type,
                           const void* pixels) {
    FORWARD_IF_GL(glTexSubImage2D(target, level, xoffset, yoffset, width, height, format, type,
                                  pixels));
    State& s = S();
    // A negative size is INVALID_VALUE and a texture with no image yet is
    // INVALID_OPERATION, as the spec orders them; an empty sub-image of a
    // texture that has one is legal and does nothing. It used to be
    // INVALID_OPERATION as well.
    if (width < 0 || height < 0) { setError(GL_INVALID_VALUE); return; }
    Tex* t = boundTexture(target);
    if (!t || !t->tex || (t->storage_levels && level >= t->storage_levels)) {
        setError(GL_INVALID_OPERATION);
        return;
    }
    if (width == 0 || height == 0) return;
    Upload up;
    if (!preparePixels(format, type, width, height, C().unpack_alignment,
                       (const uint8_t*)pixels, s.scratch_bytes, &up)) {
        setError(GL_INVALID_ENUM);
        return;
    }
    // The same four channels in the other byte order: GL_BGRA_EXT into a
    // texture made GL_RGBA, or the reverse. APPLE_texture_format_BGRA8888 has
    // one internal format for both, so the driver takes either into the other,
    // and here they are two Metal formats. A runtime that composes its stage
    // on the processor makes a GL_RGBA texture with no pixels and uploads every
    // frame of it as BGRA; refused with the formats below, its texture stayed
    // empty and its screen black.
    const bool red_and_blue_swapped =
        up.layout.base == t->base &&
        ((up.layout.fmt == MTLPixelFormatBGRA8Unorm && t->fmt == MTLPixelFormatRGBA8Unorm) ||
         (up.layout.fmt == MTLPixelFormatRGBA8Unorm && t->fmt == MTLPixelFormatBGRA8Unorm));
    if (!red_and_blue_swapped && (up.layout.fmt != t->fmt || up.layout.base != t->base)) {
        once("glTexSubImage2D format differs from the texture");
        return;
    }
    if (!up.bytes) return;
    if (red_and_blue_swapped) {
        // Written in the texture's own order. A tightly packed upload is the
        // guest's own memory, which is not this function's to rewrite, so the
        // rows are copied out before the two bytes change places.
        const size_t size = (size_t)up.bytes_per_row * height;
        if (up.bytes != s.scratch_bytes.data()) {
            const char* from = static_cast<const char*>(up.bytes);
            s.scratch_bytes.assign(from, from + size);
        }
        uint8_t* px = reinterpret_cast<uint8_t*>(s.scratch_bytes.data());
        for (size_t i = 0; i + 3 < size; i += 4) std::swap(px[i], px[i + 2]);
        up.bytes = s.scratch_bytes.data();
    }
    // The hazard the full upload above has, and the same answer -- writeTexture
    // decides between writing in place and putting the write on the GPU's own
    // timeline. Nothing here stalls any more.
    //
    // This used to say a partial upload into a texture the frame is still
    // drawing with is rare, and call flushCommands() for it -- a commit and a
    // *waitUntilCompleted*, a full GPU round trip on the main thread. It is not
    // rare, and a guest playing a film shows what that costs: three or four
    // whole-plane uploads every movie frame, twenty a second.
    //
    // It was then made to orphan the texture instead when the sub-image covered
    // the whole level, which was right in principle and never fired for a guest
    // playing a film. Movie planes live in *power-of-two* textures --
    // 512x512 and 256x256 -- and the pictures put into them are the movie's own
    // size, 320x480 and 160x240. The sub-image is never the level, so the test
    // was false every time and the round trip stayed exactly where it was.
    //
    // A partial write cannot be answered by renaming, because the pixels outside
    // it have to survive; so it is answered the way the real GL driver answers
    // it, by copying the new texels through a buffer the GPU reads *after* the
    // draws already encoded and before the ones still to come. Ordering rather
    // than waiting, which is the whole difference.
    writeTexture(*t, level, xoffset, yoffset, width, height, up.bytes, up.bytes_per_row);
}
