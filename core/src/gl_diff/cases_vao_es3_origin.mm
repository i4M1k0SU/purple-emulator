// Part of core/src/gl_diff.mm: buildCases(): vertex array objects and buffer mapping, the ES 3.0 calls, and the framebuffer's origin.
    // ---- vertex array objects and buffer mapping
    //
    // Two families that ES 3.0 folded in from extensions, so both are reachable
    // from an ES 2.0 context as well -- and both had answers here that were
    // wrong rather than absent, which is why they are the ones the Metal arm
    // implements for real. Each is run twice, once through each spelling, so
    // that the two are measured to mean the same thing rather than assumed to.

    // Does a bind put a whole set of attribute pointers back?
    //
    // Two objects, each recording a quad's worth of vertices out of a buffer of
    // its own, and the third draw is the one that matters: it happens after a
    // bind and specifies nothing, so it draws whatever the bind restored. What
    // was here before this -- names handed out and nothing behind them -- draws
    // the second object's blue quad three times.
    auto vao_body = [](Ctx& cx) {
        std::string log;
        GLuint p = buildProgram(kVs, kFsColour, &log);
        if (!p) { cx.refuse("the program would not link: " + log); return; }
        // Two interleaved position+colour buffers: a red quad on the left of
        // the target, a blue one on the right.
        const float red[4] = {1, 0, 0, 1}, blue[4] = {0, 0, 1, 1};
        Quad left = makeQuad(-1.0f, -1.0f, 0.0f, 1.0f, 0.0f, red);
        Quad right = makeQuad(0.0f, -1.0f, 1.0f, 1.0f, 0.0f, blue);
        GLuint bufs[4] = {0, 0, 0, 0};
        glGenBuffers(4, bufs);
        const std::pair<GLuint, const void*> uploads[4] = {
            {bufs[0], left.pos}, {bufs[1], left.col},
            {bufs[2], right.pos}, {bufs[3], right.col}};
        const GLsizeiptr sizes[4] = {sizeof left.pos, sizeof left.col,
                                     sizeof right.pos, sizeof right.col};
        for (int i = 0; i < 4; ++i) {
            glBindBuffer(GL_ARRAY_BUFFER, uploads[i].first);
            glBufferData(GL_ARRAY_BUFFER, sizes[i], uploads[i].second, GL_STATIC_DRAW);
        }
        GLuint vao[2] = {0, 0};
        glGenVertexArrays(2, vao);
        if (!vao[0] || !vao[1]) {
            cx.refuse("glGenVertexArrays handed out no names");
            return;
        }
        for (int i = 0; i < 2; ++i) {
            glBindVertexArray(vao[i]);
            glEnableVertexAttribArray(0);
            glEnableVertexAttribArray(1);
            glBindBuffer(GL_ARRAY_BUFFER, bufs[2 * i]);
            glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, nullptr);
            glBindBuffer(GL_ARRAY_BUFFER, bufs[2 * i + 1]);
            glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, 0, nullptr);
        }
        glUseProgram(p);
        // Blue over the whole target, then red over the left half from the
        // object that recorded it -- and nothing between the bind and the draw.
        glBindVertexArray(vao[1]);
        glDrawArrays(GL_TRIANGLES, 0, 6);
        glBindVertexArray(vao[0]);
        glDrawArrays(GL_TRIANGLES, 0, 6);
    };
    cs.push_back({"vao-es2", "a vertex array object through GL_OES_vertex_array_object",
                  vao_body});
    cs.push_back({"vao-es3", "the same object through ES 3.0's own spelling", vao_body,
                  true});

    // And that deleting the bound one binds zero, which is the sentence that
    // decides whether the attributes a guest set before it ever made an object
    // come back or stay lost.
    //
    // Every array here is buffer-backed, object zero's included. The first
    // version of this case gave object zero client-side pointers, which is what
    // an ES 2.0 guest uses and which OES_vertex_array_object permits -- and the
    // draw after the delete segfaulted inside Apple's software renderer,
    // gleRunVertexSubmitImmediate on a null pointer. Whatever that is, it is
    // the driver's and not something a 64x64 quad can settle; ES 3.0 forbids
    // client arrays in a non-zero object anyway, so buffers are the form of
    // this question both spellings agree about.
    cs.push_back({"vao-delete-binds-zero",
                  "the attributes of object zero after the bound object is deleted",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1}, blue[4] = {0, 0, 1, 1};
                      Quad left = makeQuad(-1.0f, -1.0f, 0.0f, 1.0f, 0.0f, red);
                      Quad right = makeQuad(0.0f, -1.0f, 1.0f, 1.0f, 0.0f, blue);
                      GLuint b[4] = {0, 0, 0, 0};
                      glGenBuffers(4, b);
                      const void* src[4] = {left.pos, left.col, right.pos, right.col};
                      const GLsizeiptr len[4] = {sizeof left.pos, sizeof left.col,
                                                 sizeof right.pos, sizeof right.col};
                      for (int i = 0; i < 4; ++i) {
                          glBindBuffer(GL_ARRAY_BUFFER, b[i]);
                          glBufferData(GL_ARRAY_BUFFER, len[i], src[i], GL_STATIC_DRAW);
                      }
                      glUseProgram(p);
                      // Object zero's state: the red quad on the left.
                      glEnableVertexAttribArray(0);
                      glEnableVertexAttribArray(1);
                      glBindBuffer(GL_ARRAY_BUFFER, b[0]);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, nullptr);
                      glBindBuffer(GL_ARRAY_BUFFER, b[1]);
                      glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, 0, nullptr);
                      GLuint vao = 0;
                      glGenVertexArrays(1, &vao);
                      if (!vao) { cx.refuse("glGenVertexArrays handed out no names"); return; }
                      glBindVertexArray(vao);
                      glEnableVertexAttribArray(0);
                      glEnableVertexAttribArray(1);
                      glBindBuffer(GL_ARRAY_BUFFER, b[2]);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, nullptr);
                      glBindBuffer(GL_ARRAY_BUFFER, b[3]);
                      glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, 0, nullptr);
                      glDrawArrays(GL_TRIANGLES, 0, 6);
                      glDeleteVertexArrays(1, &vao);
                      glDrawArrays(GL_TRIANGLES, 0, 6);
                  },
                  true});

    // A buffer written through a mapping rather than through glBufferSubData,
    // and written by the *guest* -- so this is the whole path: the shim asks
    // the backend for a host address, hands the guest a block of its own
    // window, and copies it back at the unmap. Both arms take the same route
    // and differ only in where the host address came from.
    cs.push_back({"map-buffer-range",
                  "a vertex buffer filled through glMapBufferRange from guest memory",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float green[4] = {0, 1, 0, 1};
                      Quad q = makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.0f, green);
                      GLuint pos = 0, col = 0;
                      glGenBuffers(1, &pos);
                      glGenBuffers(1, &col);
                      glBindBuffer(GL_ARRAY_BUFFER, col);
                      glBufferData(GL_ARRAY_BUFFER, sizeof q.col, q.col, GL_STATIC_DRAW);
                      glBindBuffer(GL_ARRAY_BUFFER, pos);
                      glBufferData(GL_ARRAY_BUFFER, sizeof q.pos, nullptr, GL_STREAM_DRAW);
                      // Through the shim, with a guest register frame, because
                      // the guest-side bounce buffer is half of what is being
                      // measured and nothing a host caller does goes near it.
                      cx.gl1("_glMapBufferRange",
                             {GL_ARRAY_BUFFER, 0, (uint32_t)sizeof q.pos,
                              GL_MAP_WRITE_BIT | GL_MAP_INVALIDATE_BUFFER_BIT});
                      uint32_t block = cx.cpu.r[0];
                      if (!block) { cx.refuse("glMapBufferRange answered null"); return; }
                      memcpy(cx.memory->host(block), q.pos, sizeof q.pos);
                      cx.gl1("_glUnmapBuffer", {GL_ARRAY_BUFFER});
                      glUseProgram(p);
                      glEnableVertexAttribArray(0);
                      glEnableVertexAttribArray(1);
                      glBindBuffer(GL_ARRAY_BUFFER, pos);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, nullptr);
                      glBindBuffer(GL_ARRAY_BUFFER, col);
                      glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, 0, nullptr);
                      glDrawArrays(GL_TRIANGLES, 0, 6);
                  },
                  true});

    // The same, with GL_MAP_FLUSH_EXPLICIT_BIT -- which is how Unity's
    // DataBufferGLES30 maps -- so that the bridge's flush path is what delivers
    // the bytes rather than the unmap.
    //
    // The buffer is pre-filled with a small quad in the corner and the mapping
    // rewrites it into a large one. That is deliberate: if the flush delivered
    // nothing the case draws the small quad rather than nothing at all, so a
    // failure is a different picture instead of two blank framebuffers
    // agreeing -- which is the way this harness has been fooled before.
    //
    // What is *not* asserted is that the un-flushed part of a mapping survives.
    // GL permits an implementation to flush more than it was asked to, so the
    // whole range is written and the whole range is flushed.
    cs.push_back({"map-buffer-flush-explicit",
                  "a mapping delivered by glFlushMappedBufferRange, the way "
                  "Unity's GLES3 buffers are written",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float amber[4] = {1, 0.75f, 0, 1};
                      Quad small = makeQuad(-1.0f, -1.0f, -0.75f, -0.75f, 0.0f, amber);
                      Quad big = makeQuad(-0.75f, -0.75f, 0.75f, 0.75f, 0.0f, amber);
                      GLuint pos = 0, col = 0;
                      glGenBuffers(1, &pos);
                      glGenBuffers(1, &col);
                      glBindBuffer(GL_ARRAY_BUFFER, col);
                      glBufferData(GL_ARRAY_BUFFER, sizeof big.col, big.col, GL_STATIC_DRAW);
                      glBindBuffer(GL_ARRAY_BUFFER, pos);
                      glBufferData(GL_ARRAY_BUFFER, sizeof small.pos, small.pos,
                                   GL_STREAM_DRAW);
                      cx.gl1("_glMapBufferRange",
                             {GL_ARRAY_BUFFER, 0, (uint32_t)sizeof big.pos,
                              GL_MAP_WRITE_BIT | GL_MAP_FLUSH_EXPLICIT_BIT});
                      uint32_t block = cx.cpu.r[0];
                      if (!block) { cx.refuse("glMapBufferRange answered null"); return; }
                      memcpy(cx.memory->host(block), big.pos, sizeof big.pos);
                      cx.gl1("_glFlushMappedBufferRange",
                             {GL_ARRAY_BUFFER, 0, (uint32_t)sizeof big.pos});
                      cx.gl1("_glUnmapBuffer", {GL_ARRAY_BUFFER});
                      glUseProgram(p);
                      glEnableVertexAttribArray(0);
                      glEnableVertexAttribArray(1);
                      glBindBuffer(GL_ARRAY_BUFFER, pos);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, nullptr);
                      glBindBuffer(GL_ARRAY_BUFFER, col);
                      glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, 0, nullptr);
                      glDrawArrays(GL_TRIANGLES, 0, 6);
                  },
                  true});

    // Two buffers mapped at once, one after the other through one target, and
    // unmapped in the order they were mapped -- which is how Unity 5 fills the
    // vertices and the indices of a batch. A mapping is the buffer's and not
    // the target's: taken for the target's, the second one here replaces the
    // first, and the positions stay the small quad's.
    cs.push_back({"map-two-buffers-at-once",
                  "two vertex buffers mapped together through GL_ARRAY_BUFFER, each "
                  "flushed and unmapped after the other was mapped",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float grey[4] = {0.5f, 0.5f, 0.5f, 1}, violet[4] = {0.5f, 0, 1, 1};
                      Quad before = makeQuad(-1.0f, -1.0f, -0.75f, -0.75f, 0.0f, grey);
                      Quad after = makeQuad(-0.75f, -0.75f, 0.75f, 0.75f, 0.0f, violet);
                      const uint32_t sizes[2] = {(uint32_t)sizeof after.pos,
                                                 (uint32_t)sizeof after.col};
                      const void* old[2] = {before.pos, before.col};
                      const void* made[2] = {after.pos, after.col};
                      GLuint b[2] = {0, 0};
                      uint32_t block[2] = {0, 0};
                      glGenBuffers(2, b);
                      for (int i = 0; i < 2; ++i) {
                          glBindBuffer(GL_ARRAY_BUFFER, b[i]);
                          glBufferData(GL_ARRAY_BUFFER, sizes[i], old[i], GL_STREAM_DRAW);
                          cx.gl1("_glMapBufferRange",
                                 {GL_ARRAY_BUFFER, 0, sizes[i],
                                  GL_MAP_WRITE_BIT | GL_MAP_FLUSH_EXPLICIT_BIT});
                          block[i] = cx.cpu.r[0];
                          if (!block[i]) { cx.refuse("glMapBufferRange answered null"); return; }
                      }
                      for (int i = 0; i < 2; ++i) {
                          memcpy(cx.memory->host(block[i]), made[i], sizes[i]);
                          glBindBuffer(GL_ARRAY_BUFFER, b[i]);
                          cx.gl1("_glFlushMappedBufferRange", {GL_ARRAY_BUFFER, 0, sizes[i]});
                          cx.gl1("_glUnmapBuffer", {GL_ARRAY_BUFFER});
                          glVertexAttribPointer((GLuint)i, i ? 4 : 3, GL_FLOAT, GL_FALSE, 0,
                                                nullptr);
                          glEnableVertexAttribArray((GLuint)i);
                      }
                      glUseProgram(p);
                      glDrawArrays(GL_TRIANGLES, 0, 6);
                  },
                  true});

    // ---- the ES 3.0 calls the Metal arm answers rather than declines

    // One colour attachment, named the two ways ES 3.0 has of naming it. The
    // draw is what makes the case a picture rather than a pair of return codes:
    // a backend that took the read buffer to mean something else would read
    // back the wrong attachment, and one that took the draw buffer to mean
    // GL_NONE would read back the clear.
    cs.push_back({"es3-read-and-draw-buffer",
                  "glDrawBuffers and glReadBuffer naming colour attachment 0",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const GLenum bufs[1] = {GL_COLOR_ATTACHMENT0};
                      glDrawBuffers(1, bufs);
                      glReadBuffer(GL_COLOR_ATTACHMENT0);
                      const float teal[4] = {0, 0.6f, 0.6f, 1};
                      drawQuad(p, makeQuad(-0.5f, -1.0f, 0.5f, 1.0f, 0.0f, teal), false);
                  },
                  true});

    // A hint, and the whole of what is being measured is that it stays one: the
    // depth attachment is thrown away between two draws that both write colour,
    // and the colour has to survive. A backend that read "invalidate" as
    // "discard the framebuffer" loses the first quad.
    cs.push_back({"es3-invalidate-depth",
                  "glInvalidateFramebuffer on the depth attachment between two draws",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1}, blue[4] = {0, 0, 1, 1};
                      drawQuad(p, makeQuad(-1.0f, -1.0f, 0.0f, 1.0f, 0.0f, red), false);
                      const GLenum att[1] = {GL_DEPTH_ATTACHMENT};
                      glInvalidateFramebuffer(GL_FRAMEBUFFER, 1, att);
                      drawQuad(p, makeQuad(0.0f, -1.0f, 1.0f, 1.0f, 0.0f, blue), false);
                  },
                  true});

    // GL_RASTERIZER_DISCARD, which is not an entry point and so is not on the
    // census's list of thirty-two -- the enum half of the census is where it
    // shows up, and a guest may enable and disable it just once each. It is here
    // because the Metal arm's glEnable drops every capability it does not know
    // *silently*: the draw between these two lines would have happened, and the
    // case is the only thing that would have said so.
    cs.push_back({"es3-rasterizer-discard",
                  "a draw between glEnable and glDisable of GL_RASTERIZER_DISCARD",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1}, blue[4] = {0, 0, 1, 1};
                      glEnable(GL_RASTERIZER_DISCARD);
                      drawQuad(p, makeQuad(-1.0f, -1.0f, 0.0f, 1.0f, 0.0f, red), false);
                      glDisable(GL_RASTERIZER_DISCARD);
                      drawQuad(p, makeQuad(0.0f, -1.0f, 1.0f, 1.0f, 0.0f, blue), false);
                  },
                  true});

    // The rest of ES 3.0 is decoded by the bridge and nothing else -- the GL
    // arm forwards it and the Metal arm declines most of it -- so what can go
    // wrong is the decoding, and a picture cannot say much about that. This
    // case is round trips instead: each arm is given the calls the way a guest
    // makes them and asked for the answers back, and the first wrong one is a
    // refusal that names it. Both arms then agree on an empty frame, which is
    // the weak evidence the table marks, and the refusal is the strong kind.
    cs.push_back({"es3-bridge-round-trips",
                  "samplers, unsigned uniforms, glGetStringi and glGetFragDataLocation "
                  "through the bridge, and what the Metal arm answers for each",
                  [](Ctx& cx) {
                      std::string bad;
                      auto expect = [&](bool ok, const std::string& what) {
                          if (!ok && bad.empty()) bad = what;
                      };
                      auto word = [&](uint32_t g) { return cx.memory->read<uint32_t>(g); };
                      uint32_t out = cx.heap->alloc(16);
                      while (glGetError() != GL_NO_ERROR) {}
                      if (cx.metal) {
                          // What the specification gives a definite answer for,
                          // and the declines.
                          cx.gl1("_glIsSampler", {1});
                          expect(cx.cpu.r[0] == GL_FALSE, "glIsSampler was not GL_FALSE");
                          cx.gl1("_glGenSamplers", {1, out});
                          expect(glGetError() == GL_INVALID_OPERATION,
                                 "glGenSamplers was not declined");
                          cx.gl1("_glUniform1ui", {0xFFFFFFFFu, 7});
                          expect(glGetError() == GL_NO_ERROR,
                                 "glUniform1ui(-1) raised an error");
                          cx.gl1("_glUniform1ui", {0, 7});
                          expect(glGetError() == GL_INVALID_OPERATION,
                                 "glUniform1ui(0) was not GL_INVALID_OPERATION");
                          uint32_t o = cx.put("o", 2);
                          cx.gl1("_glGetFragDataLocation", {1, o});
                          expect(cx.cpu.r[0] == 0xFFFFFFFFu,
                                 "glGetFragDataLocation was not -1");
                      } else {
                          cx.gl1("_glGenSamplers", {1, out});
                          const uint32_t s = word(out);
                          expect(s != 0, "glGenSamplers wrote no name");
                          cx.gl1("_glBindSampler", {0, s});
                          cx.gl1("_glIsSampler", {s});
                          expect(cx.cpu.r[0] == GL_TRUE, "glIsSampler was not GL_TRUE");
                          cx.gl1("_glSamplerParameteri",
                                 {s, GL_TEXTURE_MIN_FILTER, GL_NEAREST});
                          cx.gl1("_glGetSamplerParameteriv",
                                 {s, GL_TEXTURE_MIN_FILTER, out});
                          expect(word(out) == GL_NEAREST,
                                 "glGetSamplerParameteriv did not read back GL_NEAREST");
                          cx.gl1("_glSamplerParameterf",
                                 {s, GL_TEXTURE_MIN_LOD, f2u(2.5f)});
                          cx.gl1("_glGetSamplerParameterfv", {s, GL_TEXTURE_MIN_LOD, out});
                          expect(word(out) == f2u(2.5f),
                                 "glGetSamplerParameterfv did not read back 2.5");
                          cx.gl1("_glBindSampler", {0, 0});
                          cx.gl1("_glDeleteSamplers", {1, cx.put(&s, 4)});

                          cx.gl1("_glGetStringi", {GL_EXTENSIONS, 0});
                          const uint32_t ext = cx.cpu.r[0];
                          expect(ext && !memcmp(cx.memory->host(ext), "GL_", 3),
                                 "glGetStringi(GL_EXTENSIONS, 0) is not an extension");

                          static const char* vs =
                              "#version 300 es\n"
                              "in vec4 a_pos;\n"
                              "uniform uvec2 u_n;\n"
                              "flat out uvec2 v_n;\n"
                              "void main() { v_n = u_n; gl_Position = a_pos; }\n";
                          static const char* fs =
                              "#version 300 es\n"
                              "precision mediump float;\n"
                              "flat in uvec2 v_n;\n"
                              "out vec4 o_colour;\n"
                              "void main() { o_colour = vec4(vec2(v_n), 0.0, 1.0); }\n";
                          std::string log;
                          GLuint p = buildProgram(vs, fs, &log);
                          if (!p) {
                              cx.refuse("the ES 3.00 program would not link: " + log);
                              return;
                          }
                          glUseProgram(p);
                          uint32_t name = cx.put("u_n", 4);
                          cx.gl1("_glGetUniformLocation", {p, name});
                          const uint32_t loc = cx.cpu.r[0];
                          cx.gl1("_glUniform2ui", {loc, 7, 0x80000001u});
                          cx.gl1("_glGetUniformuiv", {p, loc, out});
                          expect(word(out) == 7 && word(out + 4) == 0x80000001u,
                                 "glUniform2ui did not read back through glGetUniformuiv");
                          const uint32_t three[2] = {3, 4};
                          cx.gl1("_glUniform2uiv", {loc, 1, cx.put(three, 8)});
                          cx.gl1("_glGetUniformuiv", {p, loc, out});
                          expect(word(out) == 3 && word(out + 4) == 4,
                                 "glUniform2uiv did not read back through glGetUniformuiv");
                          uint32_t o = cx.put("o_colour", 9);
                          cx.gl1("_glGetFragDataLocation", {p, o});
                          expect(cx.cpu.r[0] == 0, "glGetFragDataLocation was not 0");
                          uint32_t names = cx.put(&name, 4);
                          cx.gl1("_glGetUniformIndices", {p, 1, names, out});
                          expect(word(out) != GL_INVALID_INDEX,
                                 "glGetUniformIndices did not find u_n");
                          glUseProgram(0);
                          expect(glGetError() == GL_NO_ERROR, "a call raised an error");
                      }
                      while (glGetError() != GL_NO_ERROR) {}
                      if (!bad.empty()) cx.refuse(bad);
                  },
                  true});

    // glIsTexture on a name glGenTextures reserved and nothing has bound yet.
    // The driver says it is no texture until the first bind, and a loader may
    // upload an image only into a name it is told is not a texture yet -- with
    // every reserved name answered as one, it uploaded nothing and drew opaque
    // black. Round trips, as above: the first wrong answer is a refusal that
    // names it, and otherwise both arms agree on an empty frame.
    cs.push_back({"is-texture-before-bind",
                  "glIsTexture on a reserved name, then bound, unbound and deleted",
                  [](Ctx& cx) {
                      std::string bad;
                      auto expect = [&](bool ok, const std::string& what) {
                          if (!ok && bad.empty()) bad = what;
                      };
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      expect(glIsTexture(t) == GL_FALSE,
                             "a name glGenTextures reserved was a texture before a bind");
                      glBindTexture(GL_TEXTURE_2D, t);
                      expect(glIsTexture(t) == GL_TRUE, "a bound name was not a texture");
                      glBindTexture(GL_TEXTURE_2D, 0);
                      expect(glIsTexture(t) == GL_TRUE, "an unbound name stopped being a texture");
                      glDeleteTextures(1, &t);
                      expect(glIsTexture(t) == GL_FALSE, "a deleted name was still a texture");
                      while (glGetError() != GL_NO_ERROR) {}
                      if (!bad.empty()) cx.refuse(bad);
                  }});

    // Names deleted and generated again, said as a colour so the two arms can
    // be subtracted. The driver hands a deleted name out again, the lowest
    // first, per kind, and skips one a bind made an object without a
    // glGen*. A counter that only climbed gave a view that tears its
    // framebuffer down in -layoutSubviews and makes it again names it had never
    // been given on a device. Each channel is a name less the first of its
    // kind, so whatever the harness generated first cancels.
    cs.push_back({"names-reused-after-delete",
                  "framebuffer, renderbuffer and texture names deleted and generated "
                  "again, and one bound without a glGen*, read back as a clear colour",
                  [](Ctx&) {
                      GLuint fb[2] = {}, rb[3] = {}, tx[2] = {};
                      glGenFramebuffers(2, fb);
                      glGenRenderbuffers(3, rb);
                      glGenTextures(2, tx);
                      glDeleteFramebuffers(1, &fb[0]);
                      glDeleteRenderbuffers(2, rb);
                      glDeleteTextures(1, &tx[0]);
                      GLuint fb2 = 0, rb2[2] = {}, tx2 = 0;
                      glGenFramebuffers(1, &fb2);
                      glGenRenderbuffers(2, rb2);
                      glGenTextures(1, &tx2);
                      const GLuint bound = rb[2] + 1;
                      glBindRenderbuffer(GL_RENDERBUFFER, bound);
                      glBindRenderbuffer(GL_RENDERBUFFER, 0);
                      GLuint rb3 = 0;
                      glGenRenderbuffers(1, &rb3);
                      auto step = [](GLuint a, GLuint b) { return (float)((int)a - (int)b + 4) / 16.0f; };
                      glClearColor(step(fb2, fb[0]), step(rb2[1], rb[0]), step(rb3, rb[0]),
                                   step(tx2, tx[0]));
                      glClear(GL_COLOR_BUFFER_BIT);
                      glDeleteFramebuffers(1, &fb[1]);
                      glDeleteFramebuffers(1, &fb2);
                      const GLuint rest[5] = {rb[2], rb2[0], rb2[1], rb3, bound};
                      glDeleteRenderbuffers(5, rest);
                      const GLuint tex_rest[2] = {tx[1], tx2};
                      glDeleteTextures(2, tex_rest);
                      while (glGetError() != GL_NO_ERROR) {}
                  }});

    // ---- the framebuffer's origin, in the one direction nothing else asks
    //
    // Every case above draws into a texture through a framebuffer object and is
    // read back with glReadPixels, and glReadPixels is where metal_gl.mm turns
    // its rows the right way up -- so the whole run measures the offscreen path
    // with a compensation applied on the way out, and cannot see whether the
    // rows were the right way up in the *texture*. Nothing did, until these.
    //
    // The two conventions: GL numbers a framebuffer's rows from the bottom and
    // Metal numbers a texture's from the top, while a texture *upload* puts row
    // zero at the same end on both (see ios32_glCopyTexSubImage2D's note). So an
    // image that arrived by glTexImage2D and an image that arrived by being
    // drawn into disagree about which way up they are, and only a case that
    // samples the second one can say so.
    //
    // The quad is one corner rather than a half, so that the picture names the
    // fault: sampled back at the wrong end of v it appears at the bottom left,
    // mirrored in x it appears at the top right, and both at once -- which is
    // what a person watching a landscape guest calls "上下左右が反転" -- puts it
    // at the bottom right.
    cs.push_back({"fbo-render-then-sample",
                  "a quad drawn into a texture through a framebuffer object, then that "
                  "texture sampled onto the target",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint flat = buildProgram(kVs, kFsColour, &log);
                      GLuint tex_prog = buildProgram(kVs, kFsTexture, &log);
                      if (!flat || !tex_prog) {
                          cx.refuse("the program would not link: " + log);
                          return;
                      }
                      GLuint t = 0, f = 0;
                      if (!renderToTexture(&t, &f, 32)) {
                          cx.refuse("the offscreen framebuffer is not complete");
                          return;
                      }
                      // Upper left in clip space, and nowhere near the middle in
                      // either axis.
                      const float orange[4] = {1.0f, 0.5f, 0.0f, 1.0f};
                      drawQuad(flat, makeQuad(-1.0f, 0.0f, 0.0f, 1.0f, 0.0f, orange), false);
                      backToTarget(cx);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glUseProgram(tex_prog);
                      glUniform1i(glGetUniformLocation(tex_prog, "u_tex"), 0);
                      drawQuad(tex_prog, makeQuad(-1, -1, 1, 1, 0, white), true);
                      glBindTexture(GL_TEXTURE_2D, 0);
                  }});

    // The same question asked of the viewport rectangle rather than of the
    // attachment. glViewport's y is measured from the bottom on both arms and
    // metal_gl.mm turns it over for Metal; whether it turns it over by the right
    // amount is only visible where the picture is read as a texture, because the
    // read-back path turns it back again. The band is off centre in y so that a
    // rectangle placed from the wrong end lands somewhere else entirely rather
    // than on itself.
    cs.push_back({"fbo-render-viewport-then-sample",
                  "an offscreen draw through a viewport band, sampled back",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint flat = buildProgram(kVs, kFsColour, &log);
                      GLuint tex_prog = buildProgram(kVs, kFsTexture, &log);
                      if (!flat || !tex_prog) {
                          cx.refuse("the program would not link: " + log);
                          return;
                      }
                      GLuint t = 0, f = 0;
                      if (!renderToTexture(&t, &f, 32)) {
                          cx.refuse("the offscreen framebuffer is not complete");
                          return;
                      }
                      glViewport(0, 20, 32, 8);
                      const float lime[4] = {0.5f, 1.0f, 0.0f, 1.0f};
                      drawQuad(flat, makeQuad(-1, -1, 1, 1, 0, lime), false);
                      backToTarget(cx);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glUseProgram(tex_prog);
                      glUniform1i(glGetUniformLocation(tex_prog, "u_tex"), 0);
                      drawQuad(tex_prog, makeQuad(-1, -1, 1, 1, 0, white), true);
                      glBindTexture(GL_TEXTURE_2D, 0);
                  }});

    // A scissor box, on the same terms and for the same reason: it is the other
    // rectangle metal_gl.mm measures from the far end of the attachment.
    cs.push_back({"fbo-render-scissored-then-sample",
                  "an offscreen draw clipped by a scissor box, sampled back",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint flat = buildProgram(kVs, kFsColour, &log);
                      GLuint tex_prog = buildProgram(kVs, kFsTexture, &log);
                      if (!flat || !tex_prog) {
                          cx.refuse("the program would not link: " + log);
                          return;
                      }
                      GLuint t = 0, f = 0;
                      if (!renderToTexture(&t, &f, 32)) {
                          cx.refuse("the offscreen framebuffer is not complete");
                          return;
                      }
                      glEnable(GL_SCISSOR_TEST);
                      glScissor(4, 22, 20, 6);
                      const float magenta[4] = {1.0f, 0.0f, 0.8f, 1.0f};
                      drawQuad(flat, makeQuad(-1, -1, 1, 1, 0, magenta), false);
                      glDisable(GL_SCISSOR_TEST);
                      backToTarget(cx);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glUseProgram(tex_prog);
                      glUniform1i(glGetUniformLocation(tex_prog, "u_tex"), 0);
                      drawQuad(tex_prog, makeQuad(-1, -1, 1, 1, 0, white), true);
                      glBindTexture(GL_TEXTURE_2D, 0);
                  }});

    // Winding, asked twice over. `cull-face` above already asks it of the
    // harness's own target -- which is offscreen, so it is the regression net
    // for anything that turns an offscreen draw over -- and this asks it of a
    // second framebuffer that is then *sampled*, which is the arrangement where
    // a flip and a winding rule have to be got right together. A backend that
    // turned the picture over and left the winding alone loses the quad
    // entirely; one that turned both over keeps it and puts it in the same
    // place as the driver.
    cs.push_back({"fbo-render-culled-then-sample",
                  "a back-face-culled pair drawn offscreen, sampled back",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint flat = buildProgram(kVs, kFsColour, &log);
                      GLuint tex_prog = buildProgram(kVs, kFsTexture, &log);
                      if (!flat || !tex_prog) {
                          cx.refuse("the program would not link: " + log);
                          return;
                      }
                      GLuint t = 0, f = 0;
                      if (!renderToTexture(&t, &f, 32)) {
                          cx.refuse("the offscreen framebuffer is not complete");
                          return;
                      }
                      glEnable(GL_CULL_FACE);
                      glCullFace(GL_BACK);
                      glFrontFace(GL_CCW);
                      const float cyan[4] = {0, 1, 1, 1}, red[4] = {1, 0, 0, 1};
                      // The wound-forwards quad survives and the reversed one
                      // does not, so the picture is a fact about the winding
                      // rule and not only about the two colours.
                      drawQuad(flat, makeQuad(-1.0f, 0.0f, 0.0f, 1.0f, 0.0f, cyan), false);
                      Quad back = makeQuad(0.0f, 0.0f, 1.0f, 1.0f, 0.0f, red);
                      reverseWinding(&back);
                      drawQuad(flat, back, false);
                      glDisable(GL_CULL_FACE);
                      backToTarget(cx);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glUseProgram(tex_prog);
                      glUniform1i(glGetUniformLocation(tex_prog, "u_tex"), 0);
                      drawQuad(tex_prog, makeQuad(-1, -1, 1, 1, 0, white), true);
                      glBindTexture(GL_TEXTURE_2D, 0);
                  }});

    // gl_PointCoord, which is the other thing that knows which way up a
    // framebuffer is. GL puts its origin at the top left of the point sprite,
    // where "top" means the larger window y; Metal's [[point_coord]] puts it at
    // the smaller row index. The two are the same corner only while the two
    // agree about which end of the attachment row zero is, so this is the case
    // that has to be looked at by anything that changes that.
    //
    // Offscreen and sampled back, like the four above, because the answer has
    // to survive the same trip they do.
    cs.push_back({"fbo-point-sprite-then-sample",
                  "a large GL_POINTS sprite shaded by gl_PointCoord, drawn offscreen",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint pt = buildProgram(kVsPoint, kFsPointCoord, &log);
                      GLuint tex_prog = buildProgram(kVs, kFsTexture, &log);
                      if (!pt || !tex_prog) {
                          cx.refuse("the program would not link: " + log);
                          return;
                      }
                      GLuint t = 0, f = 0;
                      if (!renderToTexture(&t, &f, 32)) {
                          cx.refuse("the offscreen framebuffer is not complete");
                          return;
                      }
                      // One point in the middle, sixteen pixels across, so every
                      // one of its pixels is well inside the attachment and no
                      // part of the answer depends on how an edge is rounded.
                      const float centre[3] = {0.0f, 0.0f, 0.0f};
                      glUseProgram(pt);
                      glEnableVertexAttribArray(0);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, centre);
                      glDrawArrays(GL_POINTS, 0, 1);
                      glDisableVertexAttribArray(0);
                      backToTarget(cx);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glUseProgram(tex_prog);
                      glUniform1i(glGetUniformLocation(tex_prog, "u_tex"), 0);
                      drawQuad(tex_prog, makeQuad(-1, -1, 1, 1, 0, white), true);
                      glBindTexture(GL_TEXTURE_2D, 0);
                  }});
