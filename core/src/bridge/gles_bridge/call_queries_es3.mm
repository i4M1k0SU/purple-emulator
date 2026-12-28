// Part of core/src/bridge/gles_bridge.mm: GlesBridge::call()'s chain: the is-a questions, uniforms read back, texture storage, transform feedback and queries.
    case 160:
    if (sym == "_glIsShader" || sym == "_glIsBuffer" || sym == "_glIsFramebuffer" ||
        sym == "_glIsRenderbuffer") {
        const GLuint name = a.u();
        ret(sym == "_glIsShader"       ? glIsShader(name)
            : sym == "_glIsBuffer"     ? glIsBuffer(name)
            : sym == "_glIsFramebuffer" ? glIsFramebuffer(name)
                                       : glIsRenderbuffer(name));
        return true;
    }
    case 161:
    if (sym == "_glGetUniformiv" || sym == "_glGetUniformfv") {
        const GLuint program = a.u();
        const GLint loc = a.i();
        void* out = ptr(a.u());
        if (sym == "_glGetUniformiv") glGetUniformiv(program, loc, static_cast<GLint*>(out));
        else glGetUniformfv(program, loc, static_cast<GLfloat*>(out));
        return true;
    }
    case 162:
    if (sym == "_glGetAttachedShaders") {
        const GLuint program = a.u();
        const GLsizei max = a.i();
        GLsizei* count = static_cast<GLsizei*>(ptr(a.u()));
        glGetAttachedShaders(program, max, count, static_cast<GLuint*>(ptr(a.u())));
        return true;
    }
    case 163:
    if (sym == "_glGetTexParameterfv") {
        const GLenum target = a.u();
        const GLenum pname = a.u();
        glGetTexParameterfv(target, pname, static_cast<GLfloat*>(ptr(a.u())));
        return true;
    }
    case 164:
    if (sym == "_glShaderBinary") {
        const GLsizei n = a.i();
        const GLuint* shaders = static_cast<const GLuint*>(ptr(a.u()));
        const GLenum format = a.u();
        const void* binary = ptr(a.u());
        glShaderBinary(n, shaders, format, binary, a.i());
        return true;
    }
    case 165:
    if (sym == "_glTexStorage2DEXT" || sym == "_glTexStorage2D") {
        const GLenum target = a.u();
        const GLsizei levels = a.i();
        const GLenum fmt = a.u();
        const GLsizei w = a.i(), h = a.i();
        if (target == GL_TEXTURE_2D) {
            DrawTex& d = drawTexBound();  // as glTexImage2D says it
            d.w = w;
            d.h = h;
        }
        if (sym == "_glTexStorage2DEXT") glTexStorage2DEXT(target, levels, fmt, w, h);
        else glTexStorage2D(target, levels, fmt, w, h);
        return true;
    }
    case 166:
    if (sym == "_glPushGroupMarkerEXT" || sym == "_glInsertEventMarkerEXT") {
        const GLsizei n = a.i();
        const GLchar* marker = static_cast<const GLchar*>(ptr(a.u()));
        if (sym == "_glPushGroupMarkerEXT") glPushGroupMarkerEXT(n, marker);
        else glInsertEventMarkerEXT(n, marker);
        return true;
    }
    case 167:
    if (sym == "_glPopGroupMarkerEXT") {
        glPopGroupMarkerEXT();
        return true;
    }
    case 168:
    if (sym == "_glLabelObjectEXT") {
        const GLenum type = a.u();
        const GLuint object = a.u();
        const GLsizei n = a.i();
        glLabelObjectEXT(type, object, n, static_cast<const GLchar*>(ptr(a.u())));
        return true;
    }
    case 169:
    if (sym == "_glGetObjectLabelEXT") {
        const GLenum type = a.u();
        const GLuint object = a.u();
        const GLsizei size = a.i();
        GLsizei* length = static_cast<GLsizei*>(ptr(a.u()));
        glGetObjectLabelEXT(type, object, size, length, static_cast<GLchar*>(ptr(a.u())));
        return true;
    }
    // Where a mapped buffer is, which here is the guest's block for it.
    case 170:
    if (sym == "_glGetBufferPointerv") {
        const GLenum target = a.u();
        a.u();  // GL_BUFFER_MAP_POINTER
        const uint32_t out = a.u();
        auto it = mapped_.find(bufferBoundTo(target));
        if (out && memory.regionEnd(out) >= static_cast<uint64_t>(out) + 4)
            memory.write<uint32_t>(out, it == mapped_.end() ? 0 : it->second.guest);
        return true;
    }
    case 171:
    if (sym == "_glVertexAttribPointer") {
        GLuint index = a.u();
        GLint size = a.i();
        GLenum type = a.u();
        GLboolean norm = static_cast<GLboolean>(a.u());
        (void)norm;
        GLsizei stride = a.i();
        uint32_t p = a.u();
        // With a buffer bound the last argument is a byte offset into it, not
        // a pointer, and must be passed through untouched.
        const GLint vbo = boundArrayBuffer();
        const void* addr = vbo ? reinterpret_cast<const void*>(
                                     static_cast<uintptr_t>(p))
                               : ptr(p);
        if (trace()) {
            NSLog(@"ios32:    glVertexAttribPointer idx %u size %d type %#x norm %d "
                   "stride %d %s %#x", index, size, type, norm, stride,
                  vbo ? "offset in vbo" : "client ptr", p);
            // Four records' worth, read only where the window has them: a
            // pointer set before it is drawn with is never read by GL, and a
            // guest may set one as an offset from nothing -- 0x10 -- and fill
            // in the real base before the draw. The trace read 0x10 and took
            // the launcher down with it.
            const int width = type == GL_FLOAT ? 4 : type == GL_SHORT ? 2 : 1;
            const int step = stride ? stride : width * (size > 0 ? size : 0);
            const size_t span = size_t(3) * size_t(step > 0 ? step : 0) +
                                size_t(size > 0 ? size : 0) * size_t(width);
            if (!vbo && p && !memory.readable(p, span)) {
                NSLog(@"ios32:      verts: (unreadable at %#x)", p);
            } else if (!vbo && p) {
                // Four vertices decoded by the type the guest declared, which
                // is the only way to see whether the geometry is where it
                // should be rather than what the raw bytes look like.
                char line[256];
                int n = 0;
                const uint8_t* base = static_cast<const uint8_t*>(ptr(p));
                for (int v = 0; v < 4 && n < 200; ++v) {
                    const uint8_t* rec = base + size_t(v) * size_t(step);
                    n += snprintf(line + n, sizeof line - n, " (");
                    for (int c = 0; c < size && n < 200; ++c) {
                        double val = 0;
                        if (type == GL_FLOAT) {
                            float f;
                            memcpy(&f, rec + c * 4, 4);
                            val = f;
                        } else if (type == GL_SHORT) {
                            int16_t h;
                            memcpy(&h, rec + c * 2, 2);
                            val = h;
                        } else {
                            val = rec[c];
                        }
                        n += snprintf(line + n, sizeof line - n, "%s%.1f",
                                      c ? "," : "", val);
                    }
                    n += snprintf(line + n, sizeof line - n, ")");
                }
                NSLog(@"ios32:      verts:%s", line);
            }
        }
        if (index == 2 && !vbo) {
            // Remembered so the data can be re-read at draw time. Client-side
            // arrays are read by GL when the draw happens, not when the pointer
            // is set, so those are the bytes that matter.
            tc_ptr_ = p;
            tc_stride_ = stride ? stride : 4;
            tc_size_ = size;
            tc_type_ = type;
        }
        glVertexAttribPointer(index, size, type, norm, stride, addr);
        return true;
    }
    case 172:
    if (sym == "_glDrawArrays" || sym == "_glDrawArraysInstanced") {
        GLenum mode = a.u();
        GLint first = a.i();
        GLsizei n = a.i();
        const bool instanced = sym == "_glDrawArraysInstanced";
        const GLsizei instances = instanced ? a.i() : 1;
        // Which guest code issued the draw, handed to the backend because only
        // this side has the registers. The DRAWSTATE dump has everything else
        // about a draw and nothing that says where it came from, and the
        // difference is what turns "some untextured draw" into a method's name.
        // ES 1.1 draws from the arrays the guest has switched on, and with the
        // vertex array off there are no positions to draw: the draw draws
        // nothing and raises nothing. A guest may draw its first frame before
        // its setup has enabled GL_VERTEX_ARRAY, and passed on with no program
        // behind it each of those draws comes back GL_INVALID_OPERATION.
        if (ff_.started && !ff_.array_on[0] && !guest_program_) return true;
        metalGlNoteDrawOrigin(cpu.lr() & ~1u);
        metalGlNoteClientExtent(&clientExtent, &memory);
        // Whether a sprite's coordinates and a per-point size apply; see ffBind.
        ff_.drawing_points = mode == GL_POINTS;
        // A guest that has selected a program has already answered the question
        // this pipeline exists to answer; one that has been talking to ff_
        // instead gets its answer here. An app of the era that straddles both
        // -- cocos2d shipped one -- comes through this line twice a frame with
        // a different answer each time. No fixed-function draw can happen
        // without positions to draw, either, so an unenabled vertex array says
        // this is not one.
        if (ff_.started && ff_.array_on[0] && !guest_program_ && !ffBind()) {
            once("a fixed-function draw wanted a shader variant that would not "
                 "build; the draw was dropped");
            return true;
        }
        if (trace()) {
            // The state that decides whether anything is visible: which program
            // is running, whether a texture is bound to the active unit, and
            // whether blending would throw the result away.
            GLint prog = 0, tex = 0, unit = 0, sblend = 0, dblend = 0;
            glGetIntegerv(GL_CURRENT_PROGRAM, &prog);
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &tex);
            glGetIntegerv(GL_ACTIVE_TEXTURE, &unit);
            glGetIntegerv(GL_BLEND_SRC_RGB, &sblend);
            glGetIntegerv(GL_BLEND_DST_RGB, &dblend);
            NSLog(@"ios32:    glDrawArrays %#x %d %d | err %#x prog %d tex %d unit %#x "
                   "ctx %p blend %d %s->%s", mode, first, n, glGetError(), prog, tex,
                  unit, (void*)[EAGLContext currentContext], glIsEnabled(GL_BLEND),
                  std::to_string(sblend).c_str(), std::to_string(dblend).c_str());
            traceArrays(memory, n);
        }
        if (instanced) glDrawArraysInstanced(mode, first, n, instances);
        else glDrawArrays(mode, first, n);
        // Reading a pixel back after the draw separates "nothing was drawn"
        // from "what was drawn never reached the screen" -- the two look
        // identical from outside and need completely different fixes.
        // IOS32_FBDUMP=N writes the whole framebuffer to Documents/fb.ppm after
        // the Nth draw call. A single pixel cannot tell "drew nothing" from
        // "drew something off to one side"; the frame itself can.
        if (dump_after_ && !dump_on_clear_ && ++draws_ == dump_after_) dumpFrame();
        if (trace()) {
            // The sampler's own view of the texture, asked for at the moment it
            // matters. A texture that is fine as a render target can still be
            // incomplete for sampling, and only these four values say so.
            GLint mn = 0, mg = 0, ws = 0, wt = 0, samp = -1, prog2 = 0;
            glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, &mn);
            glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, &mg);
            glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, &ws);
            glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, &wt);
            glGetIntegerv(GL_CURRENT_PROGRAM, &prog2);
            GLint loc = glGetUniformLocation(prog2, "texture");
            if (loc >= 0) glGetUniformiv(prog2, loc, &samp);
            NSLog(@"ios32:      sampler state: min %d mag %d wrap %d/%d | "
                   "\"texture\" at loc %d = unit %d", mn, mg, ws, wt, loc, samp);
        }
        // Read only where the window has all four, as the pointer's own trace
        // is: what was set may not have been a pointer the guest drew from.
        if (trace() && tc_ptr_ && tc_type_ == GL_SHORT &&
            !memory.readable(tc_ptr_, size_t(3) * size_t(tc_stride_ > 0 ? tc_stride_ : 0) + 4)) {
            NSLog(@"ios32:      texcoords at draw time: (unreadable at %#x)", tc_ptr_);
        } else if (trace() && tc_ptr_ && tc_type_ == GL_SHORT) {
            char line[160];
            int at = 0;
            const uint8_t* base = static_cast<const uint8_t*>(ptr(tc_ptr_));
            for (int v = 0; v < 4 && at < 140; ++v) {
                const uint8_t* rec = base + size_t(v) * tc_stride_;
                int16_t sx, sy;
                memcpy(&sx, rec, 2);
                memcpy(&sy, rec + 2, 2);
                at += snprintf(line + at, sizeof line - at, " (%d,%d)", sx, sy);
            }
            NSLog(@"ios32:      texcoords at draw time (size %d):%s", tc_size_, line);
        }
        if (!read_back_) {
            read_back_ = true;
            GLint bound = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
            if (bound) readTextureBack(static_cast<GLuint>(bound));
        }
        return true;
    }
    case 173:
    if (sym == "_glDrawElements" || sym == "_glDrawElementsInstanced") {
        GLenum mode = a.u();
        GLsizei count = a.i();
        GLenum type = a.u();
        uint32_t p = a.u();
        const bool instanced = sym == "_glDrawElementsInstanced";
        const GLsizei instances = instanced ? a.i() : 1;
        // With an element buffer bound the last argument is a byte offset into
        // it rather than an address, which is the same distinction
        // glVertexAttribPointer's last argument carries.
        //
        // Asked of GL rather than remembered here. This used to be a file-scope
        // GLuint updated in glBindBuffer, and it was the one piece of GL state
        // on this side that no session start cleared -- so an app that left an
        // index buffer bound handed the *next* app a binding it had never made.
        // The renderer's own copy is cleared, so the two then disagreed about
        // what the last argument means: this side passed the guest's client
        // pointer through untranslated as an "offset", the renderer read it as
        // a host address, and the process died in glDrawElements on a raw guest
        // address -- on the first draw of an app's first scene, after other
        // apps had run in the same process. Second launch, fresh process, no
        // crash -- which is the shape of every fault that comes of state
        // outliving the session that made it.
        GLint ibo = 0;
        glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &ibo);
        const void* addr = ibo ? reinterpret_cast<const void*>(
                                     static_cast<uintptr_t>(p))
                               : ptr(p);
        // And when they are the guest's own, how many of them are really there.
        // A client-side index array is read straight out of the guest window
        // with nothing behind it: the count is the guest's word for it, and a
        // guest that gets it wrong -- or a pointer that ends up near the top of
        // its region -- walks off the end and takes the process with it. The
        // draw is worth more than the tail of it, so the run is clipped to what
        // is mapped rather than refused.
        if (!ibo && addr && count > 0) {
            const unsigned isize = type == GL_UNSIGNED_BYTE    ? 1
                                   : type == GL_UNSIGNED_SHORT ? 2
                                   : type == GL_UNSIGNED_INT   ? 4
                                                               : 0;
            const uint32_t end = isize ? memory.regionEnd(p) : 0;
            const uint64_t want = static_cast<uint64_t>(count) * isize;
            if (isize && (end <= p || want > end - p)) {
                const GLsizei fits =
                    end > p ? static_cast<GLsizei>((end - p) / isize) : 0;
                once("an indexed draw reaches past the end of the guest's own "
                     "index array");
                if (index_overruns_++ < 8) {
                    NSLog(@"ios32:    glDrawElements wants %llu bytes at %#x; "
                          @"%u are mapped, so %d of %d indices",
                          (unsigned long long)want, p,
                          end > p ? end - p : 0u, fits, count);
                }
                count = fits;
                if (count <= 0) return true;
            }
        }
        if (ff_.started && !ff_.array_on[0] && !guest_program_) return true;  // as above
        metalGlNoteDrawOrigin(cpu.lr() & ~1u);  // as above
        metalGlNoteClientExtent(&clientExtent, &memory);
        ff_.drawing_points = mode == GL_POINTS;  // as above
        if (ff_.started && ff_.array_on[0] && !guest_program_ && !ffBind()) {
            once("a fixed-function draw wanted a shader variant that would not "
                 "build; the draw was dropped");
            return true;
        }
        if (trace()) {
            NSLog(@"ios32:    glDrawElements %#x count %d type %#x | err %#x %s %#x", mode,
                  count, type, glGetError(),
                  ibo ? "offset in ibo" : "client ptr", p);
            traceArrays(memory, count);
        }
        if (instanced) glDrawElementsInstanced(mode, count, type, addr, instances);
        else glDrawElements(mode, count, type, addr);
        if (dump_after_ && !dump_on_clear_ && ++draws_ == dump_after_) dumpFrame();
        return true;
    }

    // ---- OpenGL ES 3.0
    //
    // The rest of what the census found unanswered. Vertex arrays and buffer
    // mapping are above, beside the ES 2.0 calls they belong with; these are
    // the ones that exist only in ES 3.0, and every one of them is decoding a
    // guest frame and handing it to ios32_gl* -- which forwards to the driver
    // when OpenGL ES is the renderer and answers or declines for itself when
    // Metal is. See the ES 3.0 block at the end of metal_gl.mm for which is
    // which and why.
    //
    // Few guests import any of them, and what a guest does with each is
    // measured: tools/gl_census.py --enums reads the constants it passes, and
    // the forms below are the forms it uses.

    // Transform feedback -- Unity's GPU skinning, captured through
    // GL_TRANSFORM_FEEDBACK_BUFFER with GL_INTERLEAVED_ATTRIBS.
    case 174:
    if (sym == "_glGenTransformFeedbacks") {
        GLsizei n = a.i();
        glGenTransformFeedbacks(n, static_cast<GLuint*>(ptr(a.u())));
        return true;
    }
    case 175:
    if (sym == "_glDeleteTransformFeedbacks") {
        GLsizei n = a.i();
        glDeleteTransformFeedbacks(n, static_cast<const GLuint*>(ptr(a.u())));
        return true;
    }
    case 176:
    if (sym == "_glBindTransformFeedback") {
        GLenum t = a.u();
        glBindTransformFeedback(t, a.u());
        return true;
    }
    case 177:
    if (sym == "_glBeginTransformFeedback") { glBeginTransformFeedback(a.u()); return true; }
    case 178:
    if (sym == "_glEndTransformFeedback") { glEndTransformFeedback(); return true; }
    case 179:
    if (sym == "_glTransformFeedbackVaryings") {
        GLuint program = a.u();
        GLsizei count = a.i();
        uint32_t names = a.u();
        GLenum mode = a.u();
        // An array of guest pointers to strings, which has to be rebuilt as an
        // array of host pointers -- the driver dereferences both levels.
        std::vector<const GLchar*> host;
        std::vector<std::string> keep;
        host.reserve(count > 0 ? count : 0);
        keep.reserve(count > 0 ? count : 0);
        for (GLsizei i = 0; i < count && names; ++i) {
            uint32_t g = memory.read<uint32_t>(names + 4u * static_cast<uint32_t>(i));
            keep.push_back(g ? reinterpret_cast<const char*>(memory.host(g)) : "");
        }
        for (const std::string& s : keep) host.push_back(s.c_str());
        glTransformFeedbackVaryings(program, count, host.empty() ? nullptr : host.data(),
                                    mode);
        return true;
    }

    // Occlusion queries.
    case 180:
    if (sym == "_glGenQueries") {
        GLsizei n = a.i();
        glGenQueries(n, static_cast<GLuint*>(ptr(a.u())));
        return true;
    }
    case 181:
    if (sym == "_glDeleteQueries") {
        GLsizei n = a.i();
        glDeleteQueries(n, static_cast<const GLuint*>(ptr(a.u())));
        return true;
    }
    case 182:
    if (sym == "_glBeginQuery") {
        GLenum t = a.u();
        glBeginQuery(t, a.u());
        return true;
    }
    case 183:
    if (sym == "_glEndQuery") { glEndQuery(a.u()); return true; }
    case 184:
    if (sym == "_glGetQueryObjectuiv") {
        GLuint id = a.u();
        GLenum pname = a.u();
        // The result is waited for where it is not there yet, with nothing held
        // that another guest thread needs: see waitOutside. The look first
        // raises whatever error the call itself is going to, which GL keeps once.
        GLuint there = GL_TRUE;
        if (pname == GL_QUERY_RESULT) glGetQueryObjectuiv(id, GL_QUERY_RESULT_AVAILABLE, &there);
        if (!there) {
            waitOutside([&] {
                GLuint waited = 0;
                glGetQueryObjectuiv(id, GL_QUERY_RESULT, &waited);
            });
        }
        glGetQueryObjectuiv(id, pname, static_cast<GLuint*>(ptr(a.u())));
        return true;
    }

    // Uniform blocks -- Unity's constant buffers, bound through
    // GL_UNIFORM_BUFFER.
    case 185:
    if (sym == "_glGetUniformBlockIndex") {
        GLuint program = a.u();
        uint32_t name = a.u();
        ret(glGetUniformBlockIndex(
            program, name ? reinterpret_cast<const GLchar*>(memory.host(name)) : nullptr));
        return true;
    }
    case 186:
    if (sym == "_glGetActiveUniformBlockiv") {
        GLuint program = a.u();
        GLuint index = a.u();
        GLenum pname = a.u();
        glGetActiveUniformBlockiv(program, index, pname, static_cast<GLint*>(ptr(a.u())));
        return true;
    }
    case 187:
    if (sym == "_glGetActiveUniformBlockName") {
        GLuint program = a.u();
        GLuint index = a.u();
        GLsizei bufSize = a.i();
        GLsizei* length = static_cast<GLsizei*>(ptr(a.u()));
        glGetActiveUniformBlockName(program, index, bufSize, length,
                                    static_cast<GLchar*>(ptr(a.u())));
        return true;
    }
    case 188:
    if (sym == "_glGetActiveUniformsiv") {
        GLuint program = a.u();
        GLsizei count = a.i();
        const GLuint* indices = static_cast<const GLuint*>(ptr(a.u()));
        GLenum pname = a.u();
        glGetActiveUniformsiv(program, count, indices, pname,
                              static_cast<GLint*>(ptr(a.u())));
        return true;
    }
    case 189:
    if (sym == "_glUniformBlockBinding") {
        GLuint program = a.u();
        GLuint index = a.u();
        glUniformBlockBinding(program, index, a.u());
        return true;
    }
    case 190:
    if (sym == "_glBindBufferBase") {
        GLenum target = a.u();
        GLuint index = a.u();
        glBindBufferBase(target, index, a.u());
        return true;
    }

    // Framebuffers. glBindFramebuffer's ES 3.0 targets -- GL_READ_FRAMEBUFFER
    // and GL_DRAW_FRAMEBUFFER, which such a guest uses on a third of its binds --
    // need no line here: they are the same numbers as the APPLE extension's,
    // and _glBindFramebuffer passes the target through untouched.
    case 191:
    if (sym == "_glBlitFramebuffer") {
        GLint sx0 = a.i(), sy0 = a.i(), sx1 = a.i(), sy1 = a.i();
        GLint dx0 = a.i(), dy0 = a.i(), dx1 = a.i(), dy1 = a.i();
        GLbitfield mask = a.u();
        glBlitFramebuffer(sx0, sy0, sx1, sy1, dx0, dy0, dx1, dy1, mask, a.u());
        return true;
    }
    case 192:
    if (sym == "_glInvalidateFramebuffer") {
        GLenum target = a.u();
        GLsizei n = a.i();
        glInvalidateFramebuffer(target, n, static_cast<const GLenum*>(ptr(a.u())));
        return true;
    }
    case 193:
    if (sym == "_glRenderbufferStorageMultisample") {
        GLenum t = a.u();
        GLsizei samples = a.i();
        GLenum f = a.u();
        GLsizei w = a.i(), h = a.i();
        glRenderbufferStorageMultisample(t, samples, f, w, h);
        return true;
    }
    case 194:
    if (sym == "_glReadBuffer") { glReadBuffer(a.u()); return true; }
    case 195:
    if (sym == "_glDrawBuffers") {
        GLsizei n = a.i();
        glDrawBuffers(n, static_cast<const GLenum*>(ptr(a.u())));
        return true;
    }

    // The rest.
    case 196:
    if (sym == "_glTexImage3D") {
        GLenum target = a.u();
        GLint level = a.i();
        GLint internalformat = a.i();
        GLsizei w = a.i(), h = a.i(), d = a.i();
        GLint border = a.i();
        GLenum format = a.u(), type = a.u();
        glTexImage3D(target, level, internalformat, w, h, d, border, format, type,
                     unpack(a.u()));
        return true;
    }
    case 197:
    if (sym == "_glVertexAttribIPointer") {
        GLuint index = a.u();
        GLint size = a.i();
        GLenum type = a.u();
        GLsizei stride = a.i();
        uint32_t p = a.u();
        // The same two readings of one argument glVertexAttribPointer has: a
        // byte offset with a buffer bound, a guest pointer without one.
        const GLint vbo = boundArrayBuffer();
        glVertexAttribIPointer(index, size, type, stride,
                               vbo ? reinterpret_cast<const void*>(
                                         static_cast<uintptr_t>(p))
                                   : ptr(p));
        return true;
    }
    case 198:
    if (sym == "_glProgramBinary") {
        GLuint program = a.u();
        GLenum format = a.u();
        uint32_t binary = a.u();
        glProgramBinary(program, format, ptr(binary), a.i());
        return true;
    }
    case 199:
    if (sym == "_glGetProgramBinary") {
        GLuint program = a.u();
        GLsizei bufSize = a.i();
        GLsizei* length = static_cast<GLsizei*>(ptr(a.u()));
        GLenum* format = static_cast<GLenum*>(ptr(a.u()));
        glGetProgramBinary(program, bufSize, length, format, ptr(a.u()));
        return true;
    }

    // The rest of ES 3.0 the corpus calls -- 3D texture uploads, samplers,
    // indexed bindings, integer attributes and uniforms -- and the separate
    // shader objects and texture-level copy of the same era. Decoded the same
    // way as the block above and handed to ios32_gl*, which forwards to the
    // driver or answers for Metal.
    //
    // glDrawRangeElements is glDrawElements with a promise about which indices
    // it reads, which a driver may use and is allowed to ignore. It is answered
    // as glDrawElements so that a client-side index array is read through the
    // same clipping that one is, rather than through a second copy of it.
    case 200:
    if (sym == "_glDrawRangeElements") {
        const uint32_t mode = a.u();
        a.u();  // start
        a.u();  // end
        const uint32_t count = a.u(), type = a.u(), indices = a.u();
        CpuState shifted = cpu;
        shifted.r[0] = mode;
        shifted.r[1] = count;
        shifted.r[2] = type;
        shifted.r[3] = indices;
        const bool answered = call("_glDrawElements", shifted, memory, heap, err);
        cpu.r[0] = shifted.r[0];
        return answered;
    }
    case 201:
    if (sym == "_glGetStringi") {
        const GLenum name = a.u();
        const GLuint index = a.u();
        ret(toGuest(reinterpret_cast<const char*>(glGetStringi(name, index))));
        return true;
    }
    case 202:
    if (sym == "_glTexSubImage3D") {
        const GLenum target = a.u();
        const GLint level = a.i();
        const GLint xoffset = a.i();
        const GLint yoffset = a.i();
        const GLint zoffset = a.i();
        const GLsizei width = a.i();
        const GLsizei height = a.i();
        const GLsizei depth = a.i();
        const GLenum format = a.u();
        const GLenum type = a.u();
        const uint32_t pixels = a.u();
        glTexSubImage3D(target, level, xoffset, yoffset, zoffset, width, height, depth,
                        format, type, unpack(pixels));
        return true;
    }
    case 203:
    if (sym == "_glCompressedTexImage3D") {
        const GLenum target = a.u();
        const GLint level = a.i();
        const GLenum internalformat = a.u();
        const GLsizei width = a.i();
        const GLsizei height = a.i();
        const GLsizei depth = a.i();
        const GLint border = a.i();
        const GLsizei imageSize = a.i();
        const uint32_t data = a.u();
        glCompressedTexImage3D(target, level, internalformat, width, height, depth,
                               border, imageSize, unpack(data));
        return true;
    }
    case 204:
    if (sym == "_glCompressedTexSubImage3D") {
        const GLenum target = a.u();
        const GLint level = a.i();
        const GLint xoffset = a.i();
        const GLint yoffset = a.i();
        const GLint zoffset = a.i();
        const GLsizei width = a.i();
        const GLsizei height = a.i();
        const GLsizei depth = a.i();
        const GLenum format = a.u();
        const GLsizei imageSize = a.i();
        const uint32_t data = a.u();
        glCompressedTexSubImage3D(target, level, xoffset, yoffset, zoffset, width, height,
                                  depth, format, imageSize, unpack(data));
        return true;
    }
    case 205:
    if (sym == "_glTexStorage3D") {
        const GLenum target = a.u();
        const GLsizei levels = a.i();
        const GLenum internalformat = a.u();
        const GLsizei width = a.i();
        const GLsizei height = a.i();
        const GLsizei depth = a.i();
        glTexStorage3D(target, levels, internalformat, width, height, depth);
        return true;
    }
    case 206:
    if (sym == "_glCopyTexSubImage3D") {
        const GLenum target = a.u();
        const GLint level = a.i();
        const GLint xoffset = a.i();
        const GLint yoffset = a.i();
        const GLint zoffset = a.i();
        const GLint x = a.i();
        const GLint y = a.i();
        const GLsizei width = a.i();
        const GLsizei height = a.i();
        glCopyTexSubImage3D(target, level, xoffset, yoffset, zoffset, x, y, width,
                            height);
        return true;
    }
    case 207:
    if (sym == "_glFramebufferTextureLayer") {
        const GLenum target = a.u();
        const GLenum attachment = a.u();
        const GLuint texture = a.u();
        const GLint level = a.i();
        const GLint layer = a.i();
        glFramebufferTextureLayer(target, attachment, texture, level, layer);
        return true;
    }
    case 208:
    if (sym == "_glBindBufferRange") {
        const GLenum target = a.u();
        const GLuint index = a.u();
        const GLuint buffer = a.u();
        const GLintptr offset = a.i();
        const GLsizeiptr size = a.i();
        glBindBufferRange(target, index, buffer, offset, size);
        return true;
    }
    case 209:
    if (sym == "_glGetIntegeri_v") {
        const GLenum target = a.u();
        const GLuint index = a.u();
        const uint32_t data = a.u();
        glGetIntegeri_v(target, index, static_cast<GLint*>(ptr(data)));
        return true;
    }
    case 210:
    if (sym == "_glGetInteger64i_v") {
        const GLenum target = a.u();
        const GLuint index = a.u();
        const uint32_t data = a.u();
        glGetInteger64i_v(target, index, static_cast<GLint64*>(ptr(data)));
        return true;
    }
    case 211:
    if (sym == "_glGetTransformFeedbackVarying") {
        const GLuint program = a.u();
        const GLuint index = a.u();
        const GLsizei bufSize = a.i();
        const uint32_t length = a.u();
        const uint32_t size = a.u();
        const uint32_t type = a.u();
        const uint32_t name = a.u();
        glGetTransformFeedbackVarying(
            program, index, bufSize, static_cast<GLsizei*>(ptr(length)),
            static_cast<GLsizei*>(ptr(size)), static_cast<GLenum*>(ptr(type)),
            static_cast<GLchar*>(ptr(name)));
        return true;
    }
    case 212:
    if (sym == "_glPauseTransformFeedback") {
        glPauseTransformFeedback();
        return true;
    }
    case 213:
    if (sym == "_glResumeTransformFeedback") {
        glResumeTransformFeedback();
        return true;
    }
