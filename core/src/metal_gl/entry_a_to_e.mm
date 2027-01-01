// Part of core/src/metal_gl.mm: the entry points, glActiveTexture to glEnableVertexAttribArray.
// ---------------------------------------------------------------- entry points
//
// Each of these answers for the framework function of the same name. Until
// metalGlInit has run they forward, so an app that never gets a Metal layer
// behaves exactly as it did before this file existed.

using namespace ios32;

#define FORWARD_IF_GL(call)          \
    do {                             \
        if (!S().active) {           \
            call;                    \
            return;                  \
        }                            \
    } while (0)

#define FORWARD_IF_GL_R(call)        \
    do {                             \
        if (!S().active) return call; \
    } while (0)

extern "C" {

// gl_dispatch.h cannot be included here -- it renames every GL function, and
// this file needs the real ones to forward to -- so the one entry point that is
// called from another is declared by hand.
void ios32_glTexParameteri(GLenum target, GLenum pname, GLint param);

void ios32_glActiveTexture(GLenum texture) {
    // Noted before the forward: which unit is active decides which binding the
    // next question about texture completeness is about, in both arms.
    noteActiveTexture(texture);
    FORWARD_IF_GL(glActiveTexture(texture));
    int u = (int)texture - GL_TEXTURE0;
    if (u < 0 || u >= 16) { setError(GL_INVALID_ENUM); return; }
}

void ios32_glAttachShader(GLuint program, GLuint shader) {
    FORWARD_IF_GL(glAttachShader(program, shader));
    auto p = S().programs.find(program);
    auto sh = S().shaders.find(shader);
    if (p == S().programs.end() || sh == S().shaders.end()) { setError(GL_INVALID_VALUE); return; }
    if (sh->second.type == GL_VERTEX_SHADER) p->second.vs = shader;
    else p->second.fs = shader;
}

void ios32_glBindAttribLocation(GLuint program, GLuint index, const GLchar* name) {
    FORWARD_IF_GL(glBindAttribLocation(program, index, name));
    auto p = S().programs.find(program);
    if (p == S().programs.end() || !name || index >= 16) { setError(GL_INVALID_VALUE); return; }
    // A matrix's first column goes here and the rest after it. Whether they all
    // have a location is the link's to say: nothing has named its type yet.
    p->second.bound_attribs[name] = (int)index;
}

void ios32_glBindBuffer(GLenum target, GLuint buffer) {
    FORWARD_IF_GL(glBindBuffer(target, buffer));
    S().buffer_names.note(buffer);
    // A name is a buffer once it is bound, with nothing in it.
    if (buffer) S().buffers.try_emplace(buffer);
    if (target == GL_ARRAY_BUFFER) C().array_buffer = buffer;
    else if (target == GL_ELEMENT_ARRAY_BUFFER) C().element_buffer = buffer;
}

void ios32_glBindFramebuffer(GLenum target, GLuint framebuffer) {
    FORWARD_IF_GL(glBindFramebuffer(target, framebuffer));
    State& s = S();
    if (framebuffer && !s.framebuffers.count(framebuffer)) s.framebuffers[framebuffer] = Fbo();
    s.framebuffer_names.note(framebuffer);
    // The two bindings, which GL_FRAMEBUFFER sets together and the read and
    // draw targets set one at a time. The draw one is where everything goes;
    // the read one is only what a resolve or a read takes from.
    if (target != GL_DRAW_FRAMEBUFFER) C().read_fbo = framebuffer;
    if (target == GL_READ_FRAMEBUFFER) return;
    if (C().bound_fbo == framebuffer) return;
    // A clear belongs to whatever was bound when it was asked for. Metal
    // performs one only where a pass begins, so a clear still owed has to be
    // run against the old target before the new one takes its place -- and a
    // pass open on the old target has to end, because a pass is one attachment
    // from beginning to end.
    performPendingClear();
    endEncoder();
    C().bound_fbo = framebuffer;
    resolveTarget();
}

void ios32_glBindRenderbuffer(GLenum target, GLuint renderbuffer) {
    FORWARD_IF_GL(glBindRenderbuffer(target, renderbuffer));
    State& s = S();
    C().bound_rbo = renderbuffer;
    if (renderbuffer && !s.renderbuffers.count(renderbuffer)) s.renderbuffers[renderbuffer] = Rbo();
    s.renderbuffer_names.note(renderbuffer);
}

void ios32_glBindTexture(GLenum target, GLuint texture) {
    // A name a first bind made a cube map, bound as a 2D texture, or the
    // other way: GL_INVALID_OPERATION, and the binding stays what it was, as
    // the device answered. It was taken, and the name was marked the other
    // kind over whatever had already been made for it (see noteBindTexture).
    if ((target == GL_TEXTURE_2D || target == GL_TEXTURE_CUBE_MAP) && texture) {
        auto it = S().textures.find(texture);
        if (it != S().textures.end() && it->second.bound &&
            it->second.cube != (target == GL_TEXTURE_CUBE_MAP)) {
            FORWARD_IF_GL(glBindTexture(target, texture));
            setError(GL_INVALID_OPERATION);
            return;
        }
    }
    if (target == GL_TEXTURE_2D || target == GL_TEXTURE_CUBE_MAP) noteBindTexture(target, texture);
    FORWARD_IF_GL(glBindTexture(target, texture));
    if (target != GL_TEXTURE_2D && target != GL_TEXTURE_CUBE_MAP) {
        once("only GL_TEXTURE_2D and GL_TEXTURE_CUBE_MAP are implemented");
        return;
    }
}

void ios32_glBlendEquation(GLenum mode) {
    FORWARD_IF_GL(glBlendEquation(mode));
    if (!taken(isBlendEquation(mode))) return;
    C().blend.eq = C().blend.eq_a = mode;
}

void ios32_glBlendEquationSeparate(GLenum modeRGB, GLenum modeAlpha) {
    FORWARD_IF_GL(glBlendEquationSeparate(modeRGB, modeAlpha));
    if (!taken(isBlendEquation(modeRGB) && isBlendEquation(modeAlpha))) return;
    C().blend.eq = modeRGB;
    C().blend.eq_a = modeAlpha;
}

void ios32_glBlendFunc(GLenum sfactor, GLenum dfactor) {
    FORWARD_IF_GL(glBlendFunc(sfactor, dfactor));
    if (!taken(isBlendFactor(sfactor, true) && isBlendFactor(dfactor, false))) return;
    C().blend.src = C().blend.src_a = sfactor;
    C().blend.dst = C().blend.dst_a = dfactor;
}

void ios32_glBlendFuncSeparate(GLenum srcRGB, GLenum dstRGB, GLenum srcAlpha,
                               GLenum dstAlpha) {
    FORWARD_IF_GL(glBlendFuncSeparate(srcRGB, dstRGB, srcAlpha, dstAlpha));
    if (!taken(isBlendFactor(srcRGB, true) && isBlendFactor(dstRGB, false) &&
               isBlendFactor(srcAlpha, true) && isBlendFactor(dstAlpha, false)))
        return;
    C().blend.src = srcRGB;
    C().blend.dst = dstRGB;
    C().blend.src_a = srcAlpha;
    C().blend.dst_a = dstAlpha;
}

void ios32_glBufferData(GLenum target, GLsizeiptr size, const void* data, GLenum usage) {
    FORWARD_IF_GL(glBufferData(target, size, data, usage));
    State& s = S();
    GLuint name = boundBufferName(target);
    if (!name) { setError(GL_INVALID_OPERATION); return; }
    Buf& b = s.buffers[name];
    // A mapped buffer takes no new contents, and stays mapped, as an iPhone 5
    // has it. They end the mapping in ES 3.0, whose contexts are not made here.
    if (b.mapped) { setError(GL_INVALID_OPERATION); return; }
    if (b.size != (uint32_t)size || !b.buf) {
        [b.buf release];
        b.buf = [s.device newBufferWithLength:std::max<NSUInteger>(size, 1)
                                      options:MTLResourceStorageModeShared];
        b.size = (uint32_t)size;
    }
    b.usage = usage;
    if (data && b.buf) memcpy([b.buf contents], data, (size_t)size);
}

void ios32_glBufferSubData(GLenum target, GLintptr offset, GLsizeiptr size, const void* data) {
    FORWARD_IF_GL(glBufferSubData(target, offset, size, data));
    auto it = S().buffers.find(boundBufferName(target));
    if (it == S().buffers.end() || it->second.mapped) { setError(GL_INVALID_OPERATION); return; }
    if (offset < 0 || size < 0 ||
        (uint64_t)offset + (uint64_t)size > (uint64_t)it->second.size) {
        setError(GL_INVALID_VALUE);
        return;
    }
    if (data && size) memcpy((uint8_t*)[it->second.buf contents] + offset, data, (size_t)size);
}

GLenum ios32_glCheckFramebufferStatus(GLenum target) {
    FORWARD_IF_GL_R(glCheckFramebufferStatus(target));
    State& s = S();
    const GLuint fbo = C().bound_fbo;
    // Zero with no drawable behind it is not a framebuffer to be complete.
    if (noFramebufferBound()) return kFramebufferUndefined;
    auto it = s.framebuffers.find(fbo);
    if (!fbo) return GL_FRAMEBUFFER_COMPLETE;
    // A framebuffer with nothing attached at all -- made and bound, or made
    // when nothing has been attached yet -- is missing its attachment, as the
    // device said. Only that: one renderbuffer of no storage of its own is
    // still the screen's, below.
    if (it == s.framebuffers.end() ||
        (!it->second.color_tex && !it->second.color_rbo && !it->second.depth_tex &&
         !it->second.depth_rbo && !it->second.stencil_rbo))
        return GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT;
    if (it->second.color_unrenderable) return GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
    // Only a texture attachment can be found wanting. A renderbuffer with no
    // storage of its own is the screen's -- the storage an app of this era
    // gives its screen renderbuffer comes from the layer and never through
    // glRenderbufferStorage, so "nothing here" means the drawable rather than
    // an attachment that was never finished.
    if (GLuint name = it->second.color_tex) {
        auto t = s.textures.find(name);
        if (t == s.textures.end() || !t->second.tex) return GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
    }
    return GL_FRAMEBUFFER_COMPLETE;
}

void ios32_glClear(GLbitfield mask) {
    FORWARD_IF_GL(glClear(mask));
    // A bit that is no buffer's, and nothing is cleared. An iPhone 5 took ES
    // 1.1's accumulation bit in either API, and a clear of it does nothing.
    constexpr GLbitfield kAccumulation = 0x200;
    if (mask & ~(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT | kAccumulation)) {
        setError(GL_INVALID_VALUE);
        return;
    }
    LocalPool pool;
    State& s = S();
    // Nothing to clear, and not held over for the next pass either: the
    // framebuffer bound next did not ask for it. No error either: the
    // system's OpenGL ES raised none. See noFramebufferBound.
    if (noFramebufferBound()) {
        once("a clear with framebuffer 0 bound, which is no drawable in an EAGL context: "
             "nothing cleared, no error");
        return;
    }
    bool color = (mask & GL_COLOR_BUFFER_BIT) != 0;
    bool depth = (mask & GL_DEPTH_BUFFER_BIT) != 0;
    bool sten = (mask & GL_STENCIL_BUFFER_BIT) != 0;
    // The write masks apply to a clear exactly as they apply to a draw -- ES
    // 2.0 lists ColorMask and DepthMask alongside the scissor test as the
    // operations Clear goes through. So a channel held back is a channel this
    // clear does not touch, and a buffer with every channel held back is a
    // clear with nothing to do at all.
    //
    // The differential harness measures the colour half as
    // `clear-masked-then-draw`: green masked off, cleared to white, and the
    // driver writes ff00ffff where Metal wrote ffffffff. It has to, because the
    // mask lives in the pipeline state a draw is issued through and a
    // load-action clear is issued through no pipeline.
    if (color && C().color_mask == 0) color = false;
    if (depth && !C().depth_key.write) depth = false;
    // And the stencil write mask, which holds a stencil clear back the same
    // way: ES 2.0 lists StencilMask beside ColorMask and DepthMask as an
    // operation Clear goes through. Front and back are compared together
    // because a load-action clear cannot tell them apart and a guest that has
    // masked one face and not the other is asking for something this backend
    // would have to draw rather than clear.
    if (sten && C().depth_key.front.write_mask == 0 &&
        C().depth_key.back.write_mask == 0) {
        sten = false;
    }
    if (!color && !depth && !sten) return;
    // Neither a scissor box nor a partial colour mask is something a load
    // action has, so a clear under either is drawn instead -- now, with the
    // state that is in force now, rather than deferred to whatever pass opens
    // next with whatever state that has by then. Both harness cases put the
    // state back on the very next line, which is what an app that clears one
    // panel or one channel and then draws the rest of the screen does; a clear
    // that read either at pass-open time would read it after it had been
    // undone. See clearWithQuad.
    if (C().scissor_on || (color && C().color_mask != 0xF)) {
        // The stencil too: the quad writes it through a state of its own, so
        // the guest's stencil test -- the mask being cleared -- is not in the
        // way. See clearWithQuad.
        clearWithQuad(color, depth, sten);
        return;
    }
    // Metal only clears where a render pass begins, so an open pass is closed
    // and the clear is deferred to the one that replaces it -- with the values
    // it is being asked for *here*, because the guest is free to change them
    // before that pass opens and often does.
    if (s.enc) endEncoder();
    // Owed to the framebuffer bound now. A clear still owed to another one --
    // the drawable, when there was none to be had -- is given up rather than
    // carried onto this one. See GlContext::pending_clear_fbo.
    if (C().pending_clear_fbo != C().bound_fbo) {
        C().pending_clear_color = C().pending_clear_depth = false;
        C().pending_clear_stencil = false;
        C().pending_clear_fbo = C().bound_fbo;
    }
    if (color) {
        C().pending_clear_color = true;
        memcpy(C().pending_clear_rgba, C().clear_rgba, sizeof C().clear_rgba);
    }
    if (depth) {
        C().pending_clear_depth = true;
        C().pending_clear_depth_value = C().clear_depth;
    }
    if (sten) {
        C().pending_clear_stencil = true;
        C().pending_clear_stencil_value = (uint32_t)C().clear_stencil;
    }
}

void ios32_glClearColor(GLclampf red, GLclampf green, GLclampf blue, GLclampf alpha) {
    FORWARD_IF_GL(glClearColor(red, green, blue, alpha));
    // ES 1.1 holds a colour to between nought and one where ES 2.0 keeps what
    // it is given.
    const bool held = contextAPI() == 1;
    const GLfloat given[4] = {red, green, blue, alpha};
    for (int i = 0; i < 4; ++i)
        C().clear_rgba[i] = held ? std::min(std::max(given[i], 0.0f), 1.0f) : given[i];
}

void ios32_glClearDepthf(GLclampf depth) {
    FORWARD_IF_GL(glClearDepthf(depth));
    // Already a window-space depth in [0,1], the same space Metal's buffer
    // holds. It is the clip-space z that differs between the two, and the
    // translated vertex shader is where that is dealt with.
    C().clear_depth = std::min(std::max(depth, 0.0f), 1.0f);
}

void ios32_glClearStencil(GLint sten) {
    FORWARD_IF_GL(glClearStencil(sten));
    C().clear_stencil = sten;
}

void ios32_glColorMask(GLboolean red, GLboolean green, GLboolean blue, GLboolean alpha) {
    FORWARD_IF_GL(glColorMask(red, green, blue, alpha));
    C().color_mask = (uint8_t)((red ? 1 : 0) | (green ? 2 : 0) | (blue ? 4 : 0) |
                               (alpha ? 8 : 0));
}

void ios32_glCompileShader(GLuint shader) {
    FORWARD_IF_GL(glCompileShader(shader));
    // Nothing to do: a GLSL shader alone cannot be translated, because the
    // varyings and uniforms of both stages have to be reconciled. The work
    // happens at glLinkProgram.
}

// Defined further down; a paletted texture is uploaded through it.
void ios32_glTexImage2D(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum,
                        const void*);

decltype(glCompressedTexImage2D) ios32_glCompressedTexImage2D;

// Level zero has come: the levels kept for one of its size and format go in.
// Any other stays, as GL would have it, for a level zero of its own.
static void giveTheKeptLevels(Tex& t) {
    std::vector<Tex::Kept> kept;
    kept.swap(t.kept);
    for (Tex::Kept& k : kept) {
        if (k.compressed) {
            // Its own call again: it is taken as it is, or decoded where level
            // zero was, or kept once more.
            ios32_glCompressedTexImage2D(k.target, k.level, k.compressed, k.w, k.h, 0,
                                         (GLsizei)k.bytes.size(), k.bytes.data());
        } else if (isALevelOf(t, k.level, k.w, k.h, k.fmt, k.base)) {
            writeTexture(t, k.level, 0, 0, k.w, k.h, k.bytes.data(), k.bytes_per_row, cubeFace(k.target));
            noteALevel(t, k.target, k.level);
        } else {
            t.kept.push_back(std::move(k));
        }
    }
}

void ios32_glCompressedTexImage2D(GLenum target, GLint level, GLenum internalformat,
                                  GLsizei width, GLsizei height, GLint border,
                                  GLsizei imageSize, const void* data) {
    if (refusedByItsStorage(target)) return;
    // Metal only: the GL backend's own glCompressedTexImage2D refuses it.
    if (S().active && !imageSizeAllowed(width, height)) return;
    // A paletted texture, ES 1.1's own compressed format, before anything
    // else: neither backend has one. A guest may load its pictures as
    // GL_PALETTE8_R5_G6_B5_OES, indices behind a 512-byte palette, and refused,
    // every one of them came back GL_INVALID_ENUM and was never drawn.
    if (internalformat >= 0x8B90 && internalformat <= 0x8B99) {
        std::vector<std::vector<uint8_t>> levels;
        if (!data || imageSize <= 0 ||
            !ios32::expandPalettedTexture(internalformat, level, width, height,
                                          static_cast<const uint8_t*>(data),
                                          static_cast<size_t>(imageSize), &levels)) {
            setError(level > 0 ? GL_INVALID_VALUE : GL_INVALID_OPERATION);
            return;
        }
        // Four bytes a texel, so every row is already aligned whatever the
        // guest set GL_UNPACK_ALIGNMENT to.
        GLsizei w = width, h = height;
        for (size_t l = 0; l < levels.size(); ++l) {
            ios32_glTexImage2D(target, GLint(l), GL_RGBA, w, h, border, GL_RGBA,
                               GL_UNSIGNED_BYTE, levels[l].data());
            w = w > 1 ? w / 2 : 1;
            h = h > 1 ? h / 2 : 1;
        }
        // The image is the guest's paletted one, whatever it was expanded to.
        noteTextureEnvFormat(target, level, internalformat);
        return;
    }
    // The other call that defines an image -- a guest may load every one of its
    // textures this way, out of PVR files.
    noteTextureImage(target, level, width, height);
    noteTextureEnvFormat(target, level, internalformat);
    FORWARD_IF_GL(glCompressedTexImage2D(target, level, internalformat, width, height, border,
                                         imageSize, data));
    State& s = S();
    Tex* t = boundTexture(target);
    if (!t) { setError(GL_INVALID_OPERATION); return; }
    MTLPixelFormat fmt;
    switch (internalformat) {
        case GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG: fmt = MTLPixelFormatPVRTC_RGB_4BPP; break;
        case GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG: fmt = MTLPixelFormatPVRTC_RGB_2BPP; break;
        case GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG: fmt = MTLPixelFormatPVRTC_RGBA_4BPP; break;
        case GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG: fmt = MTLPixelFormatPVRTC_RGBA_2BPP; break;
        default:
            once("unsupported compressed texture format");
            setError(GL_INVALID_ENUM);
            return;
    }
    // As in glTexImage2D: a cube map is six slices of one texture, so a face
    // names a slice, and level zero of a face only re-makes the allocation when
    // the shape itself is new. A guest uploads its sky one face at a time.
    const bool cube = isCubeTarget(target);
    const int face = cubeFace(target);
    // Metal makes a PVRTC texture only square and a power of two on a side,
    // and asked for any other shape it does not answer nil: its validation
    // stops the process in -newTextureWithDescriptor:. The iPhone OS driver
    // took any power of two each way, and a guest can upload a 64x16 strip
    // in the middle of play. Such a texture is decoded here and
    // given to glTexImage2D as RGBA8, the way a paletted one is above. Its
    // smaller levels come in calls of their own and follow it: the texture is
    // RGBA8 by then, and compressed bytes cannot be written into that.
    //
    // What the decoder cannot take is still refused before a descriptor is
    // made, with the error GL gives for a size: a cube face that is not
    // square. A side that is not a power of two, which no driver took either,
    // was refused above.
    const bool pow2 = width > 0 && height > 0 && (width & (width - 1)) == 0 &&
                      (height & (height - 1)) == 0;
    // A side that is not a power of two, which IMG_texture_compression_pvrtc
    // makes GL_INVALID_OPERATION and the device answered so; and data shorter
    // than the level is, GL_INVALID_VALUE, as the device answered 31 bytes for
    // an 8x8 level of 32 -- where the upload below would have read the level
    // from past the end of what the guest handed over.
    if (!pow2) {
        setError(GL_INVALID_OPERATION);
        return;
    }
    if (data && (imageSize < 0 ||
                 size_t(imageSize) < ios32::pvrtcLevelBytes(internalformat, width, height))) {
        setError(GL_INVALID_VALUE);
        return;
    }
    if (level == 0 ? (width != height || !pow2) : t->pvrtc_decoded != 0) {
        std::vector<uint8_t> rgba;
        if (cube || (level > 0 && internalformat != t->pvrtc_decoded) ||
            (data && !ios32::decodePvrtc(internalformat, width, height,
                                         static_cast<const uint8_t*>(data),
                                         imageSize > 0 ? size_t(imageSize) : 0, &rgba))) {
            static int refused = 0;
            if (refused++ < 8)
                NSLog(@"ios32: metal: a PVRTC texture of %dx%d at level %d (format %#06x, "
                      @"%d bytes) is one neither Metal nor the decoder here will make; "
                      @"GL_INVALID_VALUE",
                      width, height, level, internalformat, imageSize);
            setError(GL_INVALID_VALUE);
            return;
        }
        static int said = 0;
        if (level == 0 && said++ < 8)
            NSLog(@"ios32: metal: a PVRTC texture of %dx%d (format %#06x) is not square, "
                  @"which Metal will not make; decoded to RGBA8 on this side",
                  width, height, internalformat);
        // Four bytes a texel, so every row is aligned whatever the guest set
        // GL_UNPACK_ALIGNMENT to. No data is an allocation, as it is there.
        ios32_glTexImage2D(target, level, GL_RGBA, width, height, border, GL_RGBA,
                           GL_UNSIGNED_BYTE, data ? rgba.data() : nullptr);
        if (level == 0) {
            t->pvrtc_decoded = internalformat;
            giveTheKeptLevels(*t);
        }
        // Decoded to RGBA8, and still the format the guest gave.
        noteTextureEnvFormat(target, level, internalformat);
        return;
    }
    // A level above zero whose level zero is still to come; see glTexImage2D.
    if (level > 0 && !isALevelOf(*t, level, width, height, fmt, t->base)) {
        if (data)
            keepTheLevel(*t, {target, level, width, height, internalformat, fmt, 0, 0,
                              std::vector<uint8_t>((const uint8_t*)data, (const uint8_t*)data + imageSize)});
        return;
    }
    // The end of a chain given smallest first is written beside it, as there.
    const bool ends_a_chain = level == 0 && t->levels_frame == s.frame_seq;
    if (level == 0 && ((!cube && !ends_a_chain) || !t->tex || t->w != width || t->fmt != fmt)) {
        t->pvrtc_decoded = 0;
        // Whatever the name held, a depth texture included, it is this now.
        dropDepthView(*t);
        t->depth = false;
        [t->tex release];
        if (cube) { t->faces = 1u << face; t->has_image = false; }
        LocalPool pool;
        MTLTextureDescriptor* d =
            cube ? [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:fmt
                                                                         size:width
                                                                    mipmapped:YES]
                 : [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                      width:width
                                                                     height:height
                                                                  mipmapped:YES];
        d.mipmapLevelCount = mipLevels(width, height);
        d.usage = MTLTextureUsageShaderRead;
        // Owned outright: the release above is the only one.
        t->tex = [s.device newTextureWithDescriptor:d];
        t->w = width;
        t->h = height;
        t->fmt = fmt;
        t->max_level = 0;
        t->levels_frame = ~0ull;
        t->sampled_frame = 0;
    }
    if (!t->tex) {
        // Said, because a compressed format Metal will not make a texture for
        // is a black model and no other line reports it: the draw that uses it
        // is well formed and the picture is the only evidence.
        once("a compressed texture could not be made");
        NSLog(@"ios32: metal: no texture for compressed format %#06x at %dx%d",
              internalformat, width, height);
        setError(GL_OUT_OF_MEMORY);
        return;
    }
    if (level == 0) giveTheKeptLevels(*t);
    if (data) {
        // What a frame still to run reads is not written under it.
        if (sampledInFlight(*t)) flushCommands();
        // PVRTC is laid out as whole twiddled images, so Metal requires the row
        // and image strides to be zero rather than computed.
        [t->tex replaceRegion:MTLRegionMake2D(0, 0, width, height)
                  mipmapLevel:level
                        slice:face
                    withBytes:data
                  bytesPerRow:0
                bytesPerImage:0];
        if (level > 0) noteALevel(*t, target, level);
        t->smp_dirty = true;
    }
}

// Replacing part of a compressed level -- which, for the formats these apps
// use, may only ever be the whole of one.
//
// That is the real rule and not a shortcut taken here. PVRTC is not a grid of
// independent blocks: a level is one twiddled image whose bytes depend on each
// other across the whole surface, which is why the upload above has to pass a
// row stride of zero. IMG_texture_compression_pvrtc says the same thing in the
// same words -- CompressedTexSubImage2D on a PVRTC texture is
// GL_INVALID_OPERATION unless it covers the entire image -- so a guest that
// asks for a corner gets from this exactly what it would get from the driver.
// Answering it by drawing nothing, or by writing the corner's bytes at the
// corner's offset, would both be pictures with no error attached.
void ios32_glCompressedTexSubImage2D(GLenum target, GLint level, GLint xoffset,
                                     GLint yoffset, GLsizei width, GLsizei height,
                                     GLenum format, GLsizei imageSize,
                                     const void* data) {
    FORWARD_IF_GL(glCompressedTexSubImage2D(target, level, xoffset, yoffset, width, height,
                                            format, imageSize, data));
    if (target != GL_TEXTURE_2D && !isCubeTarget(target)) {
        once("only GL_TEXTURE_2D and GL_TEXTURE_CUBE_MAP are implemented");
        return;
    }
    Tex* t = boundTexture(target);
    if (!t || !t->tex) { setError(GL_INVALID_OPERATION); return; }
    if (level < 0 || level >= (GLint)t->tex.mipmapLevelCount) {
        setError(GL_INVALID_VALUE);
        return;
    }
    if (t->storage_levels && level >= t->storage_levels) {
        setError(GL_INVALID_OPERATION);
        return;
    }
    // The level's own size, which is what "the entire image" means for any
    // level but the base.
    const GLsizei lw = std::max(1, t->w >> level);
    const GLsizei lh = std::max(1, t->h >> level);
    if (xoffset != 0 || yoffset != 0 || width != lw || height != lh) {
        once("a compressed texture was updated in part, which its format does "
             "not allow");
        setError(GL_INVALID_OPERATION);
        return;
    }
    // And the format has to be the one the texture was made with: the bytes are
    // read as whatever Metal thinks the texture is, so a mismatch is not a
    // rejected upload, it is a wrong picture.
    MTLPixelFormat fmt;
    switch (format) {
        case GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG: fmt = MTLPixelFormatPVRTC_RGB_4BPP; break;
        case GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG: fmt = MTLPixelFormatPVRTC_RGB_2BPP; break;
        case GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG: fmt = MTLPixelFormatPVRTC_RGBA_4BPP; break;
        case GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG: fmt = MTLPixelFormatPVRTC_RGBA_2BPP; break;
        default:
            once("unsupported compressed texture format");
            setError(GL_INVALID_ENUM);
            return;
    }
    if (fmt != t->fmt) { setError(GL_INVALID_OPERATION); return; }
    if (!data) return;
    // Data shorter than the level, as the device answered 511 bytes for a
    // 32x32 level of 512: the rest would be read from past its end.
    if (imageSize < 0 || size_t(imageSize) < ios32::pvrtcLevelBytes(format, width, height)) {
        setError(GL_INVALID_VALUE);
        return;
    }
    if (sampledInFlight(*t)) flushCommands();
    [t->tex replaceRegion:MTLRegionMake2D(0, 0, width, height)
              mipmapLevel:level
                    slice:cubeFace(target)
                withBytes:data
              bytesPerRow:0
            bytesPerImage:0];
    if (level > t->max_level) t->max_level = level;
    t->smp_dirty = true;
}

void ios32_glCopyTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset,
                               GLint x, GLint y, GLsizei width, GLsizei height) {
    FORWARD_IF_GL(glCopyTexSubImage2D(target, level, xoffset, yoffset, x, y, width, height));
    if (target != GL_TEXTURE_2D && !isCubeTarget(target)) {
        once("only GL_TEXTURE_2D and GL_TEXTURE_CUBE_MAP are implemented");
        return;
    }
    Tex* t = boundTexture(target);
    if (!t || !t->tex || width <= 0 || height <= 0) { setError(GL_INVALID_OPERATION); return; }
    if (t->fmt != MTLPixelFormatRGBA8Unorm) {
        once("the framebuffer can only be copied into an uncompressed texture");
        return;
    }
    if (level < 0 || level >= (GLint)t->tex.mipmapLevelCount || xoffset < 0 || yoffset < 0 ||
        xoffset + width > t->w || yoffset + height > t->h) {
        setError(GL_INVALID_VALUE);
        return;
    }
    // A clear still owed is part of what is being copied, so it is made to
    // happen before the copy rather than at whatever pass opens next.
    LocalPool pool;
    performPendingClear();
    // What is being drawn into cannot be read until the work already queued
    // against it has actually run -- so this stalls the pipeline exactly as
    // glReadPixels does, and for the same reason.
    flushCommands();
    id<MTLTexture> src = readTarget();
    if (!src) {
        once("the framebuffer cannot be copied before a frame has begun");
        return;
    }
    // Two conversions, and the second one is the subtle half. The drawable
    // stores blue first and the texture red first. And GL numbers framebuffer
    // rows from the bottom while a texture's rows are numbered the way they
    // were uploaded, which is the way Metal numbers them -- so the row that is
    // `r` rows up the framebuffer is `h - 1 - (y + r)` rows down the source,
    // and lands `r` rows down the texture.
    const bool swap = src.pixelFormat == MTLPixelFormatBGRA8Unorm;
    const int sh = (int)src.height, sw = (int)src.width;
    // ...and only when the source is the drawable. A texture attachment holds
    // its rows in GL's own order now -- the viewport mirrors the mapping so
    // that a sampler finds the picture the right way up -- so the row `r` rows
    // up the framebuffer is the row `y + r` down the source.
    const bool bottom_up = S().rt_top_down;
    std::vector<uint8_t> rect((size_t)width * height * 4, 0);
    // The rows wanted are a contiguous band of the source whichever direction
    // they are read in, so they are fetched in one call rather than one call a
    // row. Each -getBytes: is a trip into the driver that untiles the region it
    // is given; asking for a band of sixty-four one row at a time was sixty-four
    // of them for the same pixels, which is a cost the real driver's
    // glCopyTexSubImage2D has no equivalent of. Six apps reach this -- it is how
    // an app of this era takes its own screenshot.
    const int y_lo = bottom_up ? sh - (y + height) : y;
    const int y_hi = bottom_up ? sh - y - 1 : y + height - 1;  // inclusive
    const int band_lo = std::max(y_lo, 0), band_hi = std::min(y_hi, sh - 1);
    if (band_lo <= band_hi && x >= 0 && x + width <= sw) {
        const int band = band_hi - band_lo + 1;
        std::vector<uint8_t> src_px((size_t)width * band * 4);
        // A texture the CPU does not share is read by a blit; see
        // ios32/metal_texture_read.h, through readTargetRegion, which widens
        // a one- or two-channel target as glReadPixels does.
        readTargetRegion(src, MTLRegionMake2D(x, band_lo, width, band), src_px.data());
        for (GLsizei r = 0; r < height; ++r) {
            const int sy = bottom_up ? sh - (y + r) - 1 : y + r;
            if (sy < band_lo || sy > band_hi) continue;
            const uint8_t* row = src_px.data() + (size_t)(sy - band_lo) * width * 4;
            uint8_t* out = rect.data() + (size_t)r * width * 4;
            for (GLsizei i = 0; i < width; ++i) {
                out[i * 4 + 0] = row[i * 4 + (swap ? 2 : 0)];
                out[i * 4 + 1] = row[i * 4 + 1];
                out[i * 4 + 2] = row[i * 4 + (swap ? 0 : 2)];
                out[i * 4 + 3] = row[i * 4 + 3];
            }
        }
    }
    // Everything queued has just been waited for, so nothing is reading this
    // texture any more and the write goes straight in.
    writeTexture(*t, level, xoffset, yoffset, width, height, rect.data(),
                 (int)width * 4, cubeFace(target));
}

GLuint ios32_glCreateProgram(void) {
    FORWARD_IF_GL_R(glCreateProgram());
    GLuint n = S().next_program++;
    S().programs[n] = Prog();
    return n;
}

GLuint ios32_glCreateShader(GLenum type) {
    FORWARD_IF_GL_R(glCreateShader(type));
    GLuint n = S().next_program++;
    S().shaders[n].type = type;
    return n;
}

void ios32_glCullFace(GLenum mode) {
    FORWARD_IF_GL(glCullFace(mode));
    if (!taken(isFace(mode))) return;
    C().cull_face = mode;
}

void ios32_glDeleteBuffers(GLsizei n, const GLuint* buffers) {
    FORWARD_IF_GL(glDeleteBuffers(n, buffers));
    for (GLsizei i = 0; buffers && i < n; ++i) {
        // Deleting the buffer that is bound unbinds it, which is what GL says
        // and what the next draw needs to be true: a binding left naming a
        // buffer that is gone makes every indexed draw fail the lookup below
        // and return without drawing anything.
        if (buffers[i] && buffers[i] == C().array_buffer) C().array_buffer = 0;
        if (buffers[i] && buffers[i] == C().element_buffer) C().element_buffer = 0;
        S().buffer_names.give(buffers[i]);
        auto it = S().buffers.find(buffers[i]);
        if (it == S().buffers.end()) continue;
        [it->second.buf release];
        S().buffers.erase(it);
    }
}

void ios32_glDeleteFramebuffers(GLsizei n, const GLuint* framebuffers) {
    FORWARD_IF_GL(glDeleteFramebuffers(n, framebuffers));
    State& s = S();
    for (GLsizei i = 0; framebuffers && i < n; ++i) {
        s.framebuffer_names.give(framebuffers[i]);
        auto it = s.framebuffers.find(framebuffers[i]);
        if (it == s.framebuffers.end()) continue;
        if (C().bound_fbo == framebuffers[i]) {
            // GL puts the binding back to the default when what is bound is
            // deleted, and a pass still open is against a target that no
            // longer exists.
            endEncoder();
            C().bound_fbo = 0;
        }
        [it->second.implicit_depth release];
        [it->second.implicit_color release];
        s.framebuffers.erase(it);
    }
    resolveTarget();
}

void ios32_glDeleteProgram(GLuint program) {
    FORWARD_IF_GL(glDeleteProgram(program));
    auto it = S().programs.find(program);
    if (it == S().programs.end()) return;
    [it->second.vfn release];
    [it->second.ffn release];
    // Any pipeline built from it is now unreachable and would keep the
    // functions alive; drop those too.
    for (auto p = S().pipelines.begin(); p != S().pipelines.end();) {
        if (p->first.program == program) {
            [p->second release];
            p = S().pipelines.erase(p);
        } else {
            ++p;
        }
    }
    S().programs.erase(it);
}

void ios32_glDeleteRenderbuffers(GLsizei n, const GLuint* renderbuffers) {
    FORWARD_IF_GL(glDeleteRenderbuffers(n, renderbuffers));
    State& s = S();
    for (GLsizei i = 0; renderbuffers && i < n; ++i) {
        s.renderbuffer_names.give(renderbuffers[i]);
        // Off every framebuffer it was attached to. GL detaches it from the
        // bound one and leaves the others an orphan nothing can name; here a
        // framebuffer keeps names, and a name handed out again would bring
        // the next renderbuffer into a framebuffer that never asked for it.
        for (auto& [fname, f] : s.framebuffers) {
            if (renderbuffers[i] && f.color_rbo == renderbuffers[i]) f.color_rbo = 0;
            if (renderbuffers[i] && f.depth_rbo == renderbuffers[i]) f.depth_rbo = 0;
        }
        auto it = s.renderbuffers.find(renderbuffers[i]);
        if (it == s.renderbuffers.end()) continue;
        if (C().bound_rbo == renderbuffers[i]) C().bound_rbo = 0;
        // A pass cannot outlive the attachment it is writing to.
        if (it->second.tex && it->second.tex == s.rt_color) endEncoder();
        // The texture may still be an attachment of a pass that has not been
        // committed, so it goes to the command buffer to release rather than
        // being dropped here.
        if (it->second.tex && s.cmd) {
            id<MTLTexture> t = it->second.tex;
            [s.cmd addCompletedHandler:^(id<MTLCommandBuffer>) { [t release]; }];
        } else {
            [it->second.tex release];
        }
        s.renderbuffers.erase(it);
    }
    resolveTarget();
}

void ios32_glDeleteShader(GLuint shader) {
    FORWARD_IF_GL(glDeleteShader(shader));
    // The source is kept: GL lets a shader be deleted while a program still
    // references it, and here the source is the only record of what to link.
}

void ios32_glDeleteTextures(GLsizei n, const GLuint* textures) {
    for (GLsizei i = 0; textures && i < n; ++i) noteDeleteTexture(textures[i]);
    FORWARD_IF_GL(glDeleteTextures(n, textures));
    bool detached = false;
    for (GLsizei i = 0; textures && i < n; ++i) {
        S().texture_names.give(textures[i]);
        // Off every framebuffer, for the reason a renderbuffer is; see
        // ios32_glDeleteRenderbuffers.
        for (auto& [fname, f] : S().framebuffers) {
            if (textures[i] && f.color_tex == textures[i]) { f.color_tex = 0; detached = true; }
            if (textures[i] && f.depth_tex == textures[i]) { f.depth_tex = 0; detached = true; }
        }
        auto it = S().textures.find(textures[i]);
        if (it == S().textures.end()) continue;
        // A pass cannot outlive the attachment it is writing to.
        if (it->second.tex && it->second.tex == S().rt_color) endEncoder();
        dropDepthView(it->second);
        [it->second.tex release];
        [it->second.smp release];
        S().textures.erase(it);
        for (int u = 0; u < 16; ++u)
            if (C().unit_texture[u] == textures[i]) C().unit_texture[u] = 0;
    }
    if (detached) resolveTarget();
}

void ios32_glDepthFunc(GLenum func) {
    FORWARD_IF_GL(glDepthFunc(func));
    if (!taken(isComparison(func))) return;
    C().depth_key.func = func;
}

void ios32_glDepthMask(GLboolean flag) {
    FORWARD_IF_GL(glDepthMask(flag));
    C().depth_key.write = flag != GL_FALSE;
}

void ios32_glDetachShader(GLuint program, GLuint shader) {
    FORWARD_IF_GL(glDetachShader(program, shader));
    auto p = S().programs.find(program);
    if (p == S().programs.end()) { setError(GL_INVALID_VALUE); return; }
    // Which of the two slots it was in is the whole of what there is to undo,
    // and forgetting it costs nothing until something links again -- a program
    // with no vertex shader will not link, and glLinkProgram says so. The usual
    // caller detaches straight after a successful link, so that the shader
    // objects can go, and never links that program again.
    if (p->second.vs == shader) p->second.vs = 0;
    else if (p->second.fs == shader) p->second.fs = 0;
    else setError(GL_INVALID_OPERATION);
}

void ios32_glDisable(GLenum cap) {
    FORWARD_IF_GL(glDisable(cap));
    switch (cap) {
        case GL_BLEND: C().blend.on = false; break;
        case GL_DEPTH_TEST: C().depth_key.test = false; break;
        case GL_STENCIL_TEST: C().depth_key.stencil = false; break;
        case GL_SCISSOR_TEST: C().scissor_on = false; applyViewportAndScissor(); break;
        case GL_CULL_FACE: C().cull_on = false; break;
        case GL_POLYGON_OFFSET_FILL: C().polygon_offset_on = false; break;
        case GL_RASTERIZER_DISCARD: C().rasterizer_discard = false; break;
        case GL_DITHER: C().dither = false; break;
        case GL_SAMPLE_ALPHA_TO_COVERAGE: C().alpha_to_coverage = false; break;
        case GL_SAMPLE_COVERAGE: C().coverage_on = false; break;
        default: break;
    }
}

void ios32_glDisableVertexAttribArray(GLuint index) {
    FORWARD_IF_GL(glDisableVertexAttribArray(index));
    if (index >= 16) { setError(GL_INVALID_VALUE); return; }
    C().attribs[index].enabled = false;
}

void ios32_glEnable(GLenum cap) {
    FORWARD_IF_GL(glEnable(cap));
    switch (cap) {
        case GL_BLEND: C().blend.on = true; break;
        case GL_DEPTH_TEST: C().depth_key.test = true; break;
        case GL_STENCIL_TEST: C().depth_key.stencil = true; break;
        case GL_SCISSOR_TEST: C().scissor_on = true; applyViewportAndScissor(); break;
        case GL_CULL_FACE: C().cull_on = true; break;
        case GL_POLYGON_OFFSET_FILL: C().polygon_offset_on = true; break;
        case GL_RASTERIZER_DISCARD: C().rasterizer_discard = true; break;
        case GL_DITHER: C().dither = true; break;
        case GL_SAMPLE_ALPHA_TO_COVERAGE: C().alpha_to_coverage = true; break;
        case GL_SAMPLE_COVERAGE: C().coverage_on = true; break;
        default: break;
    }
}

void ios32_glEnableVertexAttribArray(GLuint index) {
    FORWARD_IF_GL(glEnableVertexAttribArray(index));
    if (index >= 16) { setError(GL_INVALID_VALUE); return; }
    C().attribs[index].enabled = true;
}
