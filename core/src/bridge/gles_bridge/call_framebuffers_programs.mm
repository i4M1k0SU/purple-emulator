// Part of core/src/bridge/gles_bridge.mm: GlesBridge::call()'s chain: compressed textures, framebuffers, renderbuffers, shaders and programs.
    case 54:
    if (sym == "_glCompressedTexImage2D") {
        GLenum target = a.u();
        GLint level = a.i();
        GLenum internal = a.u();
        GLsizei w = a.i(), h = a.i();
        GLint border = a.i();
        GLsizei size = a.i();
        uint32_t data = a.u();
        if (level == 0 && target == GL_TEXTURE_2D) {
            DrawTex& d = drawTexBound();
            d.w = w;
            d.h = h;
        }
        // The same line its uncompressed twin has always had. This one said
        // nothing at all, so a texture that arrives this way is invisible to
        // every question asked of the log -- "which textures did the guest
        // upload" answers a list this one is not in, and a model drawn with it
        // looks like a model with no texture.
        if (trace()) {
            GLint b = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &b);
            const uint8_t* sp = static_cast<const uint8_t*>(ptr(data));
            uint32_t nz = 0;
            const uint32_t lim = size > 0 && size < 4096 ? uint32_t(size) : 4096;
            if (sp) for (uint32_t i = 0; i < lim; ++i) nz += sp[i] != 0;
            NSLog(@"ios32:    glCompressedTexImage2D into texture %d: level %d "
                   "%dx%d format %#06x, %d bytes, %u of the first %u non-zero",
                  b, level, w, h, internal, size, nz, lim);
        }
        // The bytes themselves, as they arrived, when IOS32_TEXDUMP asks for
        // this size. The uncompressed dump decodes what it writes; there is no
        // decoding one of these here, and no reading one back out of either
        // backend either -- so the file goes out as it came in and is decoded
        // off the machine. "The model is dark" is a question about the
        // picture, and this is the only way to get at the picture of a
        // compressed texture. tools/pvrtc.py reads what this writes.
        {
            GLint bound = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
            dumpCompressedTexture(bound, level, w, h, internal, size,
                                  static_cast<const uint8_t*>(ptr(data)));
        }
        glCompressedTexImage2D(target, level, internal, w, h, border, size, ptr(data));
        return true;
    }
    case 55:
    if (sym == "_glCompressedTexSubImage2D") {
        GLenum target = a.u();
        GLint level = a.i();
        GLint x = a.i(), y = a.i();
        GLsizei w = a.i(), h = a.i();
        GLenum format = a.u();
        GLsizei size = a.i();
        uint32_t data = a.u();
        glCompressedTexSubImage2D(target, level, x, y, w, h, format, size, ptr(data));
        return true;
    }

    // ---- framebuffers and renderbuffers
    case 56:
    if (sym == "_glGenFramebuffers") {
        GLsizei n = a.i();
        glGenFramebuffers(n, static_cast<GLuint*>(ptr(a.u())));
        return true;
    }
    case 57:
    if (sym == "_glDeleteFramebuffers") {
        GLsizei n = a.i();
        glDeleteFramebuffers(n, static_cast<const GLuint*>(ptr(a.u())));
        return true;
    }
    case 58:
    if (sym == "_glBindFramebuffer") {
        GLenum t = a.u();
        GLuint fb = a.u();
        if (trace()) NSLog(@"ios32:    glBindFramebuffer %u", fb);
        glBindFramebuffer(t, fb);
        return true;
    }
    case 59:
    if (sym == "_glCheckFramebufferStatus") {
        GLenum st = glCheckFramebufferStatus(a.u());
        // Always when it is not complete, whatever the trace is doing: an
        // incomplete framebuffer is a black screen with the loop still running
        // at full speed, and the guest's own line for it says only that.
        if (trace() || st != 0x8CD5) {
            NSLog(@"ios32:    glCheckFramebufferStatus -> %#x%s", st,
                  st == 0x8CD5 ? "" : " (not complete)");
        }
        // GL_FRAMEBUFFER_COMPLETE is 0x8CD5; anything else and the renderer
        // will give up before it ever draws.
        ret(st);
        return true;
    }
    case 60:
    if (sym == "_glGenRenderbuffers") {
        GLsizei n = a.i();
        GLuint* out = static_cast<GLuint*>(ptr(a.u()));
        glGenRenderbuffers(n, out);
        // The names, always and bounded. A renderbuffer belongs to the context
        // that was current when it was made, and the first name a fresh
        // context hands out is 1: a two here says the guest made it somewhere
        // else. See the drawable diagnostic in objc_bridge.mm.
        static uint64_t said = 0;
        if (out && n > 0 && ++said <= 12) {
            NSLog(@"ios32:    glGenRenderbuffers -> %u (context %p)", out[0],
                  (void*)[EAGLContext currentContext]);
        }
        return true;
    }
    case 61:
    if (sym == "_glDeleteRenderbuffers") {
        GLsizei n = a.i();
        glDeleteRenderbuffers(n, static_cast<const GLuint*>(ptr(a.u())));
        return true;
    }
    case 62:
    if (sym == "_glBindRenderbuffer") {
        GLenum t = a.u();
        GLuint rb = a.u();
        glBindRenderbuffer(t, rb);
        return true;
    }
    case 63:
    if (sym == "_glRenderbufferStorage") {
        GLenum t = a.u(), f = a.u();
        GLsizei w = a.i(), h = a.i();
        glRenderbufferStorage(t, f, w, h);
        return true;
    }
    case 64:
    if (sym == "_glFramebufferRenderbuffer") {
        GLenum t = a.u(), att = a.u(), rbt = a.u();
        glFramebufferRenderbuffer(t, att, rbt, a.u());
        return true;
    }
    case 65:
    if (sym == "_glFramebufferTexture2D") {
        GLenum t = a.u(), att = a.u(), textarget = a.u();
        GLuint tex = a.u();
        glFramebufferTexture2D(t, att, textarget, tex, a.i());
        return true;
    }
    case 66:
    if (sym == "_glReadPixels") {
        GLint x = a.i(), y = a.i();
        GLsizei w = a.i(), h = a.i();
        GLenum format = a.u(), type = a.u();
        glReadPixels(x, y, w, h, format, type, ptr(a.u()));
        return true;
    }
    case 67:
    if (sym == "_glGetRenderbufferParameteriv") {
        GLenum t = a.u(), p = a.u();
        GLint* out = static_cast<GLint*>(ptr(a.u()));
        glGetRenderbufferParameteriv(t, p, out);
        if (trace()) NSLog(@"ios32:    glGetRenderbufferParameteriv %#x -> %d", p,
                           out ? *out : -1);
        return true;
    }
    case 68:
    if (sym == "_glGetFramebufferAttachmentParameteriv") {
        GLenum t = a.u(), att = a.u(), p = a.u();
        glGetFramebufferAttachmentParameteriv(t, att, p, static_cast<GLint*>(ptr(a.u())));
        return true;
    }
    // Multisampled renderbuffers, which neither backend behind this bridge
    // has: storage of one sample, and the resolve a copy between the two
    // framebuffers -- see ios32_glResolveMultisampleFramebufferAPPLE for why
    // the copy cannot be skipped.
    case 69:
    if (sym == "_glRenderbufferStorageMultisampleAPPLE") {
        GLenum t = a.u();
        GLsizei samples = a.i();
        GLenum f = a.u();
        GLsizei w = a.i(), h = a.i();
        ios32_glRenderbufferStorageMultisampleAPPLE(t, samples, f, w, h);
        return true;
    }
    case 70:
    if (sym == "_glResolveMultisampleFramebufferAPPLE") {
        ios32_glResolveMultisampleFramebufferAPPLE();
        return true;
    }
    // A promise that the named attachments will not be read again, which lets a
    // tiler skip writing them back out. The Metal path settles its own store
    // actions when it builds a render pass and a GL driver is entitled to
    // ignore the hint outright, so there is nothing to pass on but the
    // arguments, which are checked as the extension checks them. The list is
    // read out of guest memory one name at a time, and no further than a list
    // of attachments can be long.
    case 71:
    if (sym == "_glDiscardFramebufferEXT") {
        GLenum target = a.u();
        GLsizei count = a.i();
        uint32_t list = a.u();
        std::vector<GLenum> names;
        for (GLsizei i = 0; list && i < count && i < 16; ++i)
            names.push_back(memory.read<uint32_t>(list + 4 * static_cast<uint32_t>(i)));
        ios32_glDiscardFramebufferEXT(target, count < 0 ? count : static_cast<GLsizei>(names.size()),
                                      names.data());
        return true;
    }

    // ---- shaders and programs
    case 72:
    if (sym == "_glCreateShader") { ret(glCreateShader(a.u())); return true; }
    case 73:
    if (sym == "_glDeleteShader") { glDeleteShader(a.u()); return true; }
    case 74:
    if (sym == "_glCompileShader") {
        GLuint sh = a.u();
        glCompileShader(sh);
        // A guest that checks GL_COMPILE_STATUS reports the failure to itself
        // and then silently does nothing; without this the only symptom is a
        // black screen.
        GLint ok = GL_FALSE;
        glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
        if (!ok) {
            GLint len = 0;
            glGetShaderiv(sh, GL_INFO_LOG_LENGTH, &len);
            std::string log(len > 0 ? len : 1, '\0');
            if (len > 0) glGetShaderInfoLog(sh, len, nullptr, &log[0]);
            NSLog(@"ios32: shader %u failed to compile: %s", sh, log.c_str());
        }
        return true;
    }
    case 75:
    if (sym == "_glShaderSource") {
        GLuint shader = a.u();
        GLsizei count = a.i();
        uint32_t strings = a.u();
        uint32_t lengths = a.u();
        // An array of guest pointers, each of which needs translating.
        std::vector<const GLchar*> src(count);
        std::vector<GLint> len(count);
        for (GLsizei i = 0; i < count; ++i) {
            uint32_t g = memory.read<uint32_t>(strings + i * 4);
            src[i] = reinterpret_cast<const GLchar*>(ptr(g));
            len[i] = lengths ? memory.read<int32_t>(lengths + i * 4) : -1;
        }
        // IOS32_SHADER=solid replaces every fragment shader with a constant
        // colour. If the screen turns that colour, the geometry, the program
        // and the draw calls are all sound and only the texture sampling is
        // not -- which is two very different bugs telling the same black story.
        const char* mode = getenv("IOS32_SHADER");
        // IOS32_SHADER=dump prints what the guest handed over, whole. The
        // Metal arm's commonest failure is a shader it will not translate, and
        // the error names a line of the *generated* MSL rather than of the
        // GLSL, so the only way to read the two against each other is to have
        // the GLSL. It is also the only way to see which of a shader library's
        // variants a guest actually compiles -- an app ships hundreds and
        // reaches a dozen.
        if (mode && strcmp(mode, "dump") == 0) {
            for (GLsizei i = 0; i < count; ++i) {
                std::string body;
                if (!src[i]) body = "(null)";
                else if (len[i] >= 0) body.assign(src[i], (size_t)len[i]);
                else body = src[i];
                // Printed with line feeds whatever the source ends its lines
                // with, and the count of what it had: a carriage return alone
                // is a line end to the language and not to a log, where the
                // whole shader would read as one line.
                size_t cr = 0, crlf = 0;
                for (size_t k = 0; k < body.size(); ++k) {
                    if (body[k] != '\r') continue;
                    if (k + 1 < body.size() && body[k + 1] == '\n') {
                        ++crlf;
                        body.erase(k, 1);
                    } else {
                        ++cr;
                        body[k] = '\n';
                    }
                }
                if (cr || crlf)
                    NSLog(@"ios32: shader %u source [%d/%d] ends %zu lines with CR and %zu "
                          @"with CR LF",
                          shader, i + 1, count, cr, crlf);
                NSLog(@"ios32: shader %u source [%d/%d]:\n%s", shader, i + 1, count,
                      body.c_str());
            }
            glShaderSource(shader, count, src.data(), lengths ? len.data() : nullptr);
            return true;
        }
        if (mode && count > 0) {
            std::string body(src[0] ? src[0] : "");
            if (body.find("gl_FragColor") != std::string::npos) {
                // The names this shader gives its texture coordinate and its
                // texture: the first vec2 it takes from the vertex stage and
                // the first sampler2D it declares, whatever its author called
                // them. The arms below sample and paint with those, so that
                // what they show is this shader's own coordinate and texture.
                const std::string uv = firstDeclared(body, "varying", "vec2");
                const std::string sampler = firstDeclared(body, "uniform", "sampler2D");
                static const char* kSolid =
                    "precision mediump float;\n"
                    "void main() { gl_FragColor = vec4(0.0, 1.0, 0.0, 1.0); }\n";
                // Samples the texture and throws away everything else -- alpha,
                // vertex colour, whatever terms the shader mixed in. What is
                // left on screen is exactly what texture2D returned.
                const std::string texture = sampler.empty() ? "ios32_texture" : sampler;
                const std::string tex =
                    "precision mediump float;\n"
                    "varying mediump vec2 " + uv + ";\n"
                    "uniform sampler2D " + texture + ";\n"
                    "void main() { gl_FragColor = vec4(texture2D(" + texture + ", " + uv + ".st).rgb, 1.0); }\n";
                // Paints the interpolated texture coordinate itself. Black
                // means the coordinate never arrived; a gradient means it did
                // and the fault is in the sampling.
                const std::string paint_uv =
                    "precision mediump float;\n"
                    "varying mediump vec2 " + uv + ";\n"
                    "void main() { gl_FragColor = vec4(" + uv + ".s, " + uv + ".t, 0.0, 1.0); }\n";
                bool want_uv = strcmp(mode, "uv") == 0;
                bool want_tex = strcmp(mode, "tex") == 0;
                if ((want_tex || want_uv) && uv.empty()) {
                    // This program has no texcoord to sample with; leave it.
                    glShaderSource(shader, count, src.data(),
                                   lengths ? len.data() : nullptr);
                    return true;
                }
                // "patch" keeps the guest's own declarations -- precision
                // qualifiers included -- and rewrites only the final colour.
                // A replacement shader that declares a varying differently from
                // the vertex stage can link and still deliver nothing, so a
                // probe built that way cannot be trusted.
                if (strncmp(mode, "patch", 5) == 0) {
                    // Keeps the guest's own declarations -- precision
                    // qualifiers included -- and rewrites only the final
                    // colour. A replacement shader that declares a varying
                    // differently from the vertex stage can link and still
                    // deliver nothing, so a probe built that way cannot be
                    // trusted; this one cannot go wrong that way.
                    std::string what = mode + 5;
                    std::string expr;
                    bool needs_uv = false, needs_sampler = false;
                    if (what == "uv") {
                        expr = "vec4(" + uv + ".s, " + uv + ".t, 0.0, 1.0)";
                        needs_uv = true;
                    } else if (what == "tex") {
                        expr = "vec4(texture2D(" + sampler + ", " + uv + ".st).rgb, 1.0)";
                        needs_uv = needs_sampler = true;
                    } else if (what == "const") {
                        // A fixed coordinate takes the varying out of the
                        // question: black here means the sampler itself is not
                        // reading the texture.
                        expr = "vec4(texture2D(" + sampler + ", vec2(0.25, 0.25)).rgb, 1.0)";
                        needs_sampler = true;
                    } else {
                        expr = "vec4(0.0, 1.0, 0.0, 1.0)";
                    }
                    size_t brace = body.rfind('}');
                    bool usable =
                        brace != std::string::npos &&
                        (!needs_uv || !uv.empty()) &&
                        (!needs_sampler || !sampler.empty());
                    if (usable) {
                        std::string patched = body.substr(0, brace) +
                                              "\n  gl_FragColor = " + expr + ";\n}\n";
                        const GLchar* pp = patched.c_str();
                        NSLog(@"ios32: patched a fragment shader (%s)", mode);
                        glShaderSource(shader, 1, &pp, nullptr);
                    } else {
                        glShaderSource(shader, count, src.data(),
                                       lengths ? len.data() : nullptr);
                    }
                    return true;
                }
                const GLchar* one = want_uv ? paint_uv.c_str() : (want_tex ? tex.c_str() : kSolid);
                NSLog(@"ios32: replaced a fragment shader (%s)", mode);
                glShaderSource(shader, 1, &one, nullptr);
                return true;
            }
        }
        glShaderSource(shader, count, src.data(), lengths ? len.data() : nullptr);
        return true;
    }
    case 76:
    if (sym == "_glCreateProgram") { ret(glCreateProgram()); return true; }
    case 77:
    if (sym == "_glDeleteProgram") { glDeleteProgram(a.u()); return true; }
    case 78:
    if (sym == "_glAttachShader") {
        GLuint p = a.u();
        glAttachShader(p, a.u());
        return true;
    }
    case 79:
    if (sym == "_glDetachShader") {
        GLuint p = a.u();
        glDetachShader(p, a.u());
        return true;
    }
    case 80:
    if (sym == "_glValidateProgram") { glValidateProgram(a.u()); return true; }
    case 81:
    if (sym == "_glLinkProgram") {
        GLuint pr = a.u();
        glLinkProgram(pr);
        GLint ok = GL_FALSE;
        glGetProgramiv(pr, GL_LINK_STATUS, &ok);
        if (!ok) {
            GLint len = 0;
            glGetProgramiv(pr, GL_INFO_LOG_LENGTH, &len);
            std::string log(len > 0 ? len : 1, '\0');
            if (len > 0) glGetProgramInfoLog(pr, len, nullptr, &log[0]);
            NSLog(@"ios32: program %u failed to link: %s", pr, log.c_str());
        }
        return true;
    }
    case 82:
    if (sym == "_glUseProgram") {
        guest_program_ = a.u();
        if (trace()) NSLog(@"ios32:    glUseProgram %u", guest_program_);
        glUseProgram(guest_program_);
        return true;
    }
    case 83:
    if (sym == "_glIsProgram") { ret(glIsProgram(a.u())); return true; }
    case 84:
    if (sym == "_glGetProgramiv") {
        GLuint p = a.u();
        GLenum pname = a.u();
        glGetProgramiv(p, pname, static_cast<GLint*>(ptr(a.u())));
        return true;
    }
    case 85:
    if (sym == "_glGetShaderiv") {
        GLuint sh = a.u();
        GLenum pname = a.u();
        glGetShaderiv(sh, pname, static_cast<GLint*>(ptr(a.u())));
        return true;
    }
    // Two ints out and two more, both into buffers the guest sized: the range
    // is a pair by definition and the precision is one word. A guest can ask
    // for this inside application:didFinishLaunchingWithOptions:, and stopped
    // the launch on it.
    case 86:
    if (sym == "_glGetShaderPrecisionFormat") {
        GLenum shadertype = a.u();
        GLenum precisiontype = a.u();
        GLint* range = static_cast<GLint*>(ptr(a.u()));
        GLint* precision = static_cast<GLint*>(ptr(a.u()));
        glGetShaderPrecisionFormat(shadertype, precisiontype, range, precision);
        return true;
    }
    // Both write a length and a run of characters into buffers the guest owns
    // and sized, so both hand the driver the translated addresses and let it
    // honour that size rather than copying anything back afterwards.
    case 87:
    if (sym == "_glGetShaderInfoLog" || sym == "_glGetProgramInfoLog") {
        GLuint obj = a.u();
        GLsizei bufSize = a.i();
        GLsizei* length = static_cast<GLsizei*>(ptr(a.u()));
        GLchar* log = static_cast<GLchar*>(ptr(a.u()));
        if (sym == "_glGetShaderInfoLog") glGetShaderInfoLog(obj, bufSize, length, log);
        else glGetProgramInfoLog(obj, bufSize, length, log);
        return true;
    }
    case 88:
    if (sym == "_glGetShaderSource") {
        GLuint sh = a.u();
        GLsizei bufSize = a.i();
        GLsizei* length = static_cast<GLsizei*>(ptr(a.u()));
        glGetShaderSource(sh, bufSize, length, static_cast<GLchar*>(ptr(a.u())));
        return true;
    }
    case 89:
    if (sym == "_glGetActiveAttrib" || sym == "_glGetActiveUniform") {
        GLuint p = a.u(), index = a.u();
        GLsizei bufSize = a.i();
        GLsizei* length = static_cast<GLsizei*>(ptr(a.u()));
        GLint* size = static_cast<GLint*>(ptr(a.u()));
        GLenum* type = static_cast<GLenum*>(ptr(a.u()));
        GLchar* name = static_cast<GLchar*>(ptr(a.u()));
        if (sym == "_glGetActiveAttrib")
            glGetActiveAttrib(p, index, bufSize, length, size, type, name);
        else
            glGetActiveUniform(p, index, bufSize, length, size, type, name);
        return true;
    }
    case 90:
    if (sym == "_glGetAttribLocation") {
        GLuint p = a.u();
        ret(static_cast<uint32_t>(
            glGetAttribLocation(p, static_cast<const GLchar*>(ptr(a.u())))));
        return true;
    }
    case 91:
    if (sym == "_glBindAttribLocation") {
        GLuint p = a.u();
        GLuint idx = a.u();
        glBindAttribLocation(p, idx, static_cast<const GLchar*>(ptr(a.u())));
        return true;
    }
    case 92:
    if (sym == "_glGetUniformLocation") {
        GLuint p = a.u();
        const GLchar* name = static_cast<const GLchar*>(ptr(a.u()));
        const GLint loc = glGetUniformLocation(p, name);
        if (trace()) NSLog(@"ios32:    glGetUniformLocation %u \"%s\" -> %d", p, name ? name : "", loc);
        ret(static_cast<uint32_t>(loc));
        return true;
    }
    case 93:
    if (sym == "_glUniform1i") {
        GLint loc = a.i();
        GLint v = a.i();
        if (trace()) NSLog(@"ios32:    glUniform1i loc %d = %d", loc, v);
        glUniform1i(loc, v);
        return true;
    }
    case 94:
    if (sym == "_glUniform1f") {
        GLint loc = a.i();
        float v = a.f();
        if (trace()) NSLog(@"ios32:    glUniform1f loc %d = %g", loc, v);
        glUniform1f(loc, v);
        return true;
    }
    case 95:
    if (sym == "_glUniform2f") {
        GLint loc = a.i();
        float x = a.f(), y = a.f();
        if (trace()) NSLog(@"ios32:    glUniform2f loc %d = %g %g", loc, x, y);
        glUniform2f(loc, x, y);
        return true;
    }
    case 96:
    if (sym == "_glUniform3f") {
        GLint loc = a.i();
        float x = a.f(), y = a.f(), z = a.f();
        if (trace()) NSLog(@"ios32:    glUniform3f loc %d = %g %g %g", loc, x, y, z);
        glUniform3f(loc, x, y, z);
        return true;
    }
    case 97:
    if (sym == "_glUniform4f") {
        GLint loc = a.i();
        float x = a.f(), y = a.f(), z = a.f(), w = a.f();
        if (trace())
            NSLog(@"ios32:    glUniform4f loc %d = %g %g %g %g", loc, x, y, z, w);
        glUniform4f(loc, x, y, z, w);
        return true;
    }
    // The integer siblings of the four above. glUniform1i was written on its
    // own for the sampler case; these three arrived with a census of two apps
    // that call the float forms, because a name list that answers three of a
    // family and not the other five is the shape of gap that comes back.
    case 98:
    if (sym == "_glUniform2i" || sym == "_glUniform3i" || sym == "_glUniform4i") {
        GLint loc = a.i();
        GLint x = a.i(), y = a.i();
        if (sym == "_glUniform2i") {
            glUniform2i(loc, x, y);
        } else {
            GLint z = a.i();
            if (sym == "_glUniform3i") glUniform3i(loc, x, y, z);
            else glUniform4i(loc, x, y, z, a.i());
        }
        return true;
    }
    // The four differ only in how many floats one element of the array has.
    case 99:
    if (sym == "_glUniform1fv" || sym == "_glUniform2fv" || sym == "_glUniform3fv" ||
        sym == "_glUniform4fv") {
        GLint loc = a.i();
        GLsizei count = a.i();
        const GLfloat* v = static_cast<const GLfloat*>(ptr(a.u()));
        if (sym == "_glUniform1fv") glUniform1fv(loc, count, v);
        else if (sym == "_glUniform2fv") glUniform2fv(loc, count, v);
        else if (sym == "_glUniform3fv") glUniform3fv(loc, count, v);
        else glUniform4fv(loc, count, v);
        return true;
    }
    // And the integer four, which are the same shape. glUniform1iv is not only
    // for an ivec: it is also how an array of samplers is told which texture
    // unit each of its elements is on, which is what a program with more than
    // one texture needs before it can draw anything.
    case 100:
    if (sym == "_glUniform1iv" || sym == "_glUniform2iv" || sym == "_glUniform3iv" ||
        sym == "_glUniform4iv") {
        GLint loc = a.i();
        GLsizei count = a.i();
        const GLint* v = static_cast<const GLint*>(ptr(a.u()));
        if (sym == "_glUniform1iv") glUniform1iv(loc, count, v);
        else if (sym == "_glUniform2iv") glUniform2iv(loc, count, v);
        else if (sym == "_glUniform3iv") glUniform3iv(loc, count, v);
        else glUniform4iv(loc, count, v);
        return true;
    }
    case 101:
    if (sym == "_glUniformMatrix3fv") {
        GLint loc = a.i();
        GLsizei count = a.i();
        GLboolean transpose = static_cast<GLboolean>(a.u());
        glUniformMatrix3fv(loc, count, transpose,
                           static_cast<const GLfloat*>(ptr(a.u())));
        return true;
    }
    case 102:
    if (sym == "_glUniformMatrix4fv") {
        GLint loc = a.i();
        GLsizei count = a.i();
        GLboolean transpose = static_cast<GLboolean>(a.u());
        const GLfloat* m = static_cast<const GLfloat*>(ptr(a.u()));
        if (trace() && m) {
            NSLog(@"ios32:    glUniformMatrix4fv loc %d x%d%s: [%.3f %.3f %.3f %.3f | "
                   "%.3f %.3f %.3f %.3f | %.3f %.3f %.3f %.3f | %.3f %.3f %.3f %.3f]",
                  loc, count, transpose ? " transposed" : "", m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8], m[9],
                  m[10], m[11], m[12], m[13], m[14], m[15]);
        }
        glUniformMatrix4fv(loc, count, transpose, m);
        return true;
    }

    // ---- ES 1.1's fixed-function pipeline
    //
    // The matrix and colour calls have nowhere to go: they move the state kept
    // in ff_, and the draw that eventually follows turns all of it into a
    // program and its uniforms at once -- the only point at which the
    // combination is settled, since any part of it can change any number of
    // times in between. The array calls do have an ES 2.0 counterpart and are
    // forwarded to it as they arrive.
    case 103:
    if (sym == "_glMatrixMode") {
        ffBegin();
        GLenum m = a.u();
        // The three run consecutively, and anything outside them is a mode ES
        // 1.1 never had: the one there was stays.
        if (m != kMatrixPalette && (m < kModelview || m > kTextureMatrix)) {
            raise(GL_INVALID_ENUM);
            return true;
        }
        // The palette is a fourth destination and not a fourth stack, so
        // selecting it leaves the stack the guest was last on where it was --
        // which is what it will come back to, and what the next glPopMatrix
        // means.
        ff_.palette_mode = m == kMatrixPalette;
        if (!ff_.palette_mode) ff_.mode = m - kModelview;
        if (trace()) NSLog(@"ios32:    glMatrixMode %#x -> stack %d%s", m, ff_.mode,
                           ff_.palette_mode ? " (palette)" : "");
        return true;
    }
    case 104:
    if (sym == "_glLoadIdentity") {
        ffBegin();
        matIdentity(ffTop());
        return true;
    }
    case 105:
    if (sym == "_glLoadMatrixf") {
        ffBegin();
        // Sixteen floats, column-major, which is the order the stacks here are
        // already kept in, so the matrix replaces the top of one outright.
        if (const float* m = static_cast<const float*>(ptr(a.u()))) {
            memcpy(ffTop(), m, 16 * sizeof(float));
            if (trace())
                NSLog(@"ios32:    glLoadMatrixf onto stack %d [%g %g %g %g | %g %g %g %g | "
                       "%g %g %g %g | %g %g %g %g]", ff_.mode, m[0], m[1], m[2], m[3],
                      m[4], m[5], m[6], m[7], m[8], m[9], m[10], m[11], m[12], m[13],
                      m[14], m[15]);
        }
        return true;
    }
    case 106:
    if (sym == "_glPushMatrix") {
        ffBegin();
        // A palette matrix has nothing under it: GL answers a push or a pop
        // while it is selected with GL_INVALID_OPERATION, which here is a
        // matter of not moving a stack the guest is not talking about.
        if (ff_.palette_mode) return true;
        const int which = ffStack();
        int& top = ff_.top[which];
        // Past the end GL raises GL_STACK_OVERFLOW and leaves the stack alone,
        // at the stack's own depth (see FixedFunction::depthOf). Held behind
        // whatever error the backend already had, which GL would have kept
        // first.
        if (top + 1 < FixedFunction::depthOf(which)) {
            memcpy(ff_.stack[which][top + 1], ff_.stack[which][top],
                   16 * sizeof(float));
            ++top;
        } else if (!held_gl_error_) {
            const GLenum before = glGetError();
            held_gl_error_ = before ? before : kStackOverflow;
        }
        return true;
    }
    case 107:
    if (sym == "_glPopMatrix") {
        ffBegin();
        if (ff_.palette_mode) return true;  // as above
        // And a pop of the last matrix is GL_STACK_UNDERFLOW, the stack left
        // as it is.
        int& top = ff_.top[ffStack()];
        if (top > 0) {
            --top;
        } else if (!held_gl_error_) {
            const GLenum before = glGetError();
            held_gl_error_ = before ? before : kStackUnderflow;
        }
        return true;
    }
    case 108:
    if (sym == "_glOrthof") {
        ffBegin();
        float l = a.f(), r = a.f(), b = a.f(), t = a.f(), n = a.f(), f = a.f();
        if (trace()) {
            NSLog(@"ios32:    glOrthof %g %g %g %g %g %g onto matrix %d", l, r, b, t, n, f,
                  ff_.mode);
        }
        // A guest that sized its projection from a renderbuffer it has not
        // given storage to asks for a zero-width box. Multiplying the stack by
        // the infinities that produces loses the matrix for good, and every
        // draw after it disappears with no way back.
        if (r == l || t == b || f == n) {
            NSLog(@"ios32: glOrthof asks for an empty box (%g..%g, %g..%g, %g..%g)", l, r, b,
                  t, n, f);
            return true;
        }
        float m[16];
        matIdentity(m);
        m[0] = 2.0f / (r - l);
        m[5] = 2.0f / (t - b);
        m[10] = -2.0f / (f - n);
        m[12] = -(r + l) / (r - l);
        m[13] = -(t + b) / (t - b);
        m[14] = -(f + n) / (f - n);
        ffPostMultiply(m);
        return true;
    }
    case 109:
    if (sym == "_glFrustumf") {
        ffBegin();
        float l = a.f(), r = a.f(), b = a.f(), t = a.f(), n = a.f(), f = a.f();
        if (trace()) {
            NSLog(@"ios32:    glFrustumf %g %g %g %g %g %g onto matrix %d", l, r, b, t, n, f,
                  ff_.mode);
        }
        // The same guard glOrthof carries, plus the two this projection adds:
        // GL raises GL_INVALID_VALUE for a near or far plane at or behind the
        // eye, and dividing by their difference is what would otherwise put
        // infinities on the stack and lose every later draw.
        if (r == l || t == b || f == n || n <= 0.0f || f <= 0.0f) {
            NSLog(@"ios32: glFrustumf asks for an empty or inside-out frustum "
                  @"(%g..%g, %g..%g, near %g far %g)", l, r, b, t, n, f);
            return true;
        }
        float m[16] = {};
        m[0] = 2.0f * n / (r - l);
        m[5] = 2.0f * n / (t - b);
        m[8] = (r + l) / (r - l);
        m[9] = (t + b) / (t - b);
        m[10] = -(f + n) / (f - n);
        m[11] = -1.0f;
        m[14] = -2.0f * f * n / (f - n);
        ffPostMultiply(m);
        return true;
    }
    case 110:
    if (sym == "_glMultMatrixf") {
        ffBegin();
        // Column-major and already in the stack's own order, so it is the
        // argument of a post-multiply rather than something to transpose.
        if (const float* m = static_cast<const float*>(ptr(a.u()))) ffPostMultiply(m);
        return true;
    }
    case 111:
    if (sym == "_glTranslatef" || sym == "_glScalef") {
        ffBegin();
        float x = a.f(), y = a.f(), z = a.f();
        float m[16];
        matIdentity(m);
        if (sym == "_glTranslatef") {
            m[12] = x;
            m[13] = y;
            m[14] = z;
        } else {
            m[0] = x;
            m[5] = y;
            m[10] = z;
        }
        ffPostMultiply(m);
        return true;
    }
