// Part of core/src/gl_diff.mm: buildCases(): ES 2.0, the surface both backends implement directly.
    // ---- ES 2.0, the surface both backends implement directly

    cs.push_back({"clear", "glClear alone, read back without a draw",
                  [](Ctx&) {
                      glClearColor(0.25f, 0.5f, 0.75f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                  }});

    // Framebuffer 0 on a context that was given no drawable there, which is
    // every EAGL context: the target is cleared red, then zero is bound and a
    // clear and a draw are issued, and the target is read back. Both arms have
    // to leave it red. What each answered on the way -- the status of zero and
    // the error after the clear and after the draw -- is in the log, and in
    // the picture as three boxes along the bottom, 16 pixels each: the first
    // is white when the status was GL_FRAMEBUFFER_COMPLETE, the next white
    // when the clear raised nothing, the third white when the draw raised
    // nothing, so an arm that took zero for a real framebuffer differs from
    // one that did not even if neither touched the target.
    //
    // The system's OpenGL ES on a simulator answered status 0x8219
    // (GL_FRAMEBUFFER_UNDEFINED), glClear raised 0 and glDrawArrays raised 0:
    // black, white, white over red, and the Metal arm has to paint the same.
    // It raised GL_INVALID_FRAMEBUFFER_OPERATION for both at first -- black,
    // black, black -- and the case differed on those two boxes.
    cs.push_back({"framebuffer-zero-is-nothing",
                  "a clear and a draw with framebuffer 0 bound on a context with no "
                  "default framebuffer, and what glCheckFramebufferStatus says of it",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      glBindFramebuffer(GL_FRAMEBUFFER, 0);
                      while (glGetError() != GL_NO_ERROR) {}
                      const GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
                      while (glGetError() != GL_NO_ERROR) {}
                      glClearColor(0.0f, 1.0f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      const GLenum after_clear = glGetError();
                      const float blue[4] = {0, 0, 1, 1};
                      Quad q;
                      quad(q.pos, -1, -1, 1, 1, 0);
                      quadColours(q.col, blue);
                      quadUv(q.uv);
                      drawQuad(p, q, false);
                      const GLenum after_draw = glGetError();
                      NSLog(@"ios32: gldiff: framebuffer-zero-is-nothing (%s arm): status %#x, "
                            @"glClear raised %#x, glDrawArrays raised %#x",
                            cx.metal ? "metal" : "gl", status, after_clear, after_draw);
                      backToTarget(cx);
                      glEnable(GL_SCISSOR_TEST);
                      const bool said[3] = {status == GL_FRAMEBUFFER_COMPLETE,
                                            after_clear == GL_NO_ERROR,
                                            after_draw == GL_NO_ERROR};
                      for (int i = 0; i < 3; ++i) {
                          glScissor(16 * i, 0, 16, 8);
                          const float v = said[i] ? 1.0f : 0.0f;
                          glClearColor(v, v, v, 1.0f);
                          glClear(GL_COLOR_BUFFER_BIT);
                      }
                      glDisable(GL_SCISSOR_TEST);
                      while (glGetError() != GL_NO_ERROR) {}
                  }});

    // glRenderbufferStorage on the renderbuffer that holds a drawable's
    // storage, with a colour format. Whether the driver refuses it and keeps
    // the drawable, or replaces the storage, is what this asks: the red channel
    // is 1 when the call raised nothing, the green 1 when the renderbuffer's
    // width afterwards is still the drawable's, and the log has the numbers.
    cs.push_back({"drawable-storage-asked-again",
                  "glRenderbufferStorage(GL_RGB8) on a renderbuffer that "
                  "-renderbufferStorage:fromDrawable: filled",
                  [](Ctx& cx) {
                      GLuint rb = 0;
                      glGenRenderbuffers(1, &rb);
                      glBindRenderbuffer(GL_RENDERBUFFER, rb);
                      if (!cx.storage_from_drawable || !cx.storage_from_drawable()) {
                          glBindRenderbuffer(GL_RENDERBUFFER, 0);
                          glDeleteRenderbuffers(1, &rb);
                          cx.refuse("the renderbuffer was given no drawable storage");
                          return;
                      }
                      GLint before = 0, after = 0;
                      glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH,
                                                   &before);
                      while (glGetError() != GL_NO_ERROR) {}
                      glRenderbufferStorage(GL_RENDERBUFFER, GL_RGB8_OES, before + 8, before + 8);
                      const GLenum raised = glGetError();
                      glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH,
                                                   &after);
                      NSLog(@"ios32: gldiff: drawable-storage-asked-again (%s arm): "
                            @"glRenderbufferStorage raised %#x, width %d before and %d after",
                            cx.metal ? "metal" : "gl", raised, before, after);
                      glBindRenderbuffer(GL_RENDERBUFFER, 0);
                      glDeleteRenderbuffers(1, &rb);
                      backToTarget(cx);
                      glClearColor(raised == GL_NO_ERROR ? 1.0f : 0.0f,
                                   after == before ? 1.0f : 0.0f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      while (glGetError() != GL_NO_ERROR) {}
                  }});

    cs.push_back({"clear-scissored", "a clear inside a scissor box",
                  [](Ctx&) {
                      glEnable(GL_SCISSOR_TEST);
                      glScissor(16, 16, 32, 32);
                      glClearColor(1.0f, 0.5f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      glDisable(GL_SCISSOR_TEST);
                  }});

    // The same scissored clear, with a draw after it so that the render pass
    // certainly opens. Without the draw this only measures whether a pending
    // clear is ever applied (see `clear-scissored`); with it, what is measured
    // is whether the clear obeyed the box.
    cs.push_back({"clear-scissored-then-draw",
                  "a scissored clear followed by a draw that forces the pass open",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glEnable(GL_SCISSOR_TEST);
                      glScissor(16, 16, 32, 32);
                      glClearColor(1.0f, 0.5f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      glDisable(GL_SCISSOR_TEST);
                      const float blue[4] = {0, 0, 1, 1};
                      drawQuad(p, makeQuad(-1, -1, -0.75f, -0.75f, 0, blue), false);
                  }});

    cs.push_back({"clear-masked-then-draw",
                  "a clear under glColorMask, which GL applies to the clear as well "
                  "as to a draw",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glColorMask(GL_TRUE, GL_FALSE, GL_TRUE, GL_TRUE);
                      glClearColor(1.0f, 1.0f, 1.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      const float blue[4] = {0, 0, 1, 1};
                      drawQuad(p, makeQuad(-1, -1, -0.75f, -0.75f, 0, blue), false);
                  }});

    // The far end of the same rule, and the reason it is worth a case of its
    // own: a mask that holds every channel back is a clear with nothing to do,
    // and the difference between "write nothing" and "write everything" is the
    // whole framebuffer. The two cases together say the mask is read rather
    // than merely noticed.
    cs.push_back({"clear-masked-out",
                  "a clear with every colour channel masked off, which writes nothing",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);
                      glClearColor(1.0f, 1.0f, 1.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      const float blue[4] = {0, 0, 1, 1};
                      drawQuad(p, makeQuad(-1, -1, -0.75f, -0.75f, 0, blue), false);
                  }});

    // glDepthMask is in the same sentence of the specification as glColorMask,
    // and a depth clear it blocks is invisible until something depends on the
    // depth buffer -- so the case has to make something depend on it. The
    // target starts at depth 1; the clear asks for 0 with writes masked off,
    // which changes nothing, and the quad at window depth 0.75 passes GL_LESS.
    // Had the clear got through, the same quad would fail and the framebuffer
    // would stay black.
    cs.push_back({"clear-depth-masked",
                  "a depth clear under glDepthMask(GL_FALSE), which writes nothing",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glDepthMask(GL_FALSE);
                      glClearDepthf(0.0f);
                      glClear(GL_DEPTH_BUFFER_BIT);
                      glDepthMask(GL_TRUE);
                      glClearDepthf(1.0f);
                      glEnable(GL_DEPTH_TEST);
                      glDepthFunc(GL_LESS);
                      const float green[4] = {0, 1, 0, 1};
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.5f, green), false);
                      glDisable(GL_DEPTH_TEST);
                  }});

    cs.push_back({"draw-flat", "one untextured quad through a trivial program",
                  [red](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      Quad q = makeQuad(-1, -1, 0, 0, 0, red);
                      drawQuad(p, q, false);
                  }});

    cs.push_back({"draw-interpolated", "a quad whose four corners carry four colours",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      Quad q{};
                      quad(q.pos, -1, -1, 1, 1, 0);
                      const float c[6][4] = {{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1},
                                             {0, 1, 0, 1}, {1, 1, 0, 1}, {0, 0, 1, 1}};
                      memcpy(q.col, c, sizeof c);
                      drawQuad(p, q, false);
                  }});

    cs.push_back({"blend-over", "SRC_ALPHA/ONE_MINUS_SRC_ALPHA over an opaque quad",
                  [red, half_green](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      Quad under = makeQuad(-1, -1, 1, 1, 0, red);
                      drawQuad(p, under, false);
                      glEnable(GL_BLEND);
                      glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                      Quad over = makeQuad(-1, -1, 0, 0, 0, half_green);
                      drawQuad(p, over, false);
                      glDisable(GL_BLEND);
                  }});

    cs.push_back({"blend-additive", "glBlendFunc(ONE, ONE), the mode every particle uses",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float a[4] = {0.4f, 0.1f, 0.0f, 1.0f};
                      const float b[4] = {0.3f, 0.6f, 0.2f, 1.0f};
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, a), false);
                      glEnable(GL_BLEND);
                      glBlendFunc(GL_ONE, GL_ONE);
                      drawQuad(p, makeQuad(-1, -1, 0, 0, 0, b), false);
                      glDisable(GL_BLEND);
                  }});

    cs.push_back({"blend-separate",
                  "glBlendFuncSeparate, where the alpha channel takes a different rule",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float a[4] = {0.2f, 0.2f, 0.2f, 0.25f};
                      const float b[4] = {0.8f, 0.4f, 0.0f, 0.5f};
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, a), false);
                      glEnable(GL_BLEND);
                      glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE,
                                          GL_ONE);
                      drawQuad(p, makeQuad(-1, -1, 0, 0, 0, b), false);
                      glDisable(GL_BLEND);
                  }});

    // The constant a GL_CONSTANT_COLOR factor reads, which Metal keeps on the
    // encoder rather than in the pipeline: white over red, half and quarter
    // and whole of each channel.
    cs.push_back({"blend-constant-colour", "glBlendColor, read by GL_CONSTANT_COLOR",
                  [red](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float white[4] = {1, 1, 1, 1};
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, red), false);
                      glEnable(GL_BLEND);
                      glBlendColor(0.5f, 0.25f, 1.0f, 1.0f);
                      glBlendFunc(GL_CONSTANT_COLOR, GL_ONE_MINUS_CONSTANT_COLOR);
                      drawQuad(p, makeQuad(-1, -1, 0, 0, 0, white), false);
                      glDisable(GL_BLEND);
                      glBlendColor(0, 0, 0, 0);
                  }});
    // glDepthRangef: the same z, mapped behind the cleared depth for one quad
    // and in front of it for the other, so only the second is drawn.
    cs.push_back({"depth-range", "glDepthRangef putting one quad behind the cleared depth",
                  [red](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float green[4] = {0, 1, 0, 1};
                      glClearDepthf(0.5f);
                      glClear(GL_DEPTH_BUFFER_BIT);
                      glEnable(GL_DEPTH_TEST);
                      glDepthFunc(GL_LESS);
                      glDepthRangef(0.6f, 1.0f);
                      drawQuad(p, makeQuad(-1, -1, 0, 1, 0, red), false);
                      glDepthRangef(0.0f, 0.4f);
                      drawQuad(p, makeQuad(0, -1, 1, 1, 0, green), false);
                      glDepthRangef(0.0f, 1.0f);
                      glDisable(GL_DEPTH_TEST);
                      glClearDepthf(1.0f);
                  }});
    // glCopyTexImage2D: the corner of an interpolated quad copied into a new
    // texture and drawn back across the whole target.
    cs.push_back({"copy-tex-image", "glCopyTexImage2D of the framebuffer, drawn back",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint flat = buildProgram(kVs, kFsColour, &log);
                      GLuint tex = buildProgram(kVs, kFsTexture, &log);
                      if (!flat || !tex) { cx.refuse("a program would not link: " + log); return; }
                      Quad q{};
                      quad(q.pos, -1, -1, 1, 1, 0);
                      const float c[6][4] = {{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1},
                                             {0, 1, 0, 1}, {1, 1, 0, 1}, {0, 0, 1, 1}};
                      memcpy(q.col, c, sizeof c);
                      drawQuad(flat, q, false);
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glActiveTexture(GL_TEXTURE0);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glCopyTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 8, 8, 32, 32, 0);
                      glClearColor(0, 0, 0, 1);
                      glClear(GL_COLOR_BUFFER_BIT);
                      const float white[4] = {1, 1, 1, 1};
                      glUseProgram(tex);
                      glUniform1i(glGetUniformLocation(tex, "u_tex"), 0);
                      drawQuad(tex, makeQuad(-1, -1, 1, 1, 0, white), true);
                  }});
    // A colour from glVertexAttrib3f, with the array that would have supplied
    // one switched off: the fourth component is GL's one.
    cs.push_back({"vertex-attrib-3f", "a colour from glVertexAttrib3f, its array off",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float white[4] = {1, 1, 1, 1};
                      Quad q = makeQuad(-1, -1, 0.5f, 0.5f, 0, white);
                      glUseProgram(p);
                      glEnableVertexAttribArray(0);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, q.pos);
                      glDisableVertexAttribArray(1);
                      glVertexAttrib3f(1, 0.2f, 0.6f, 0.4f);
                      glDrawArrays(GL_TRIANGLES, 0, 6);
                      glVertexAttrib4f(1, 0, 0, 0, 1);
                  }});
    // A mat2 uniform, column-major, that swaps red and green.
    cs.push_back({"uniform-mat2", "a mat2 uniform that swaps two channels",
                  [](Ctx& cx) {
                      static const char* kFsMat2 =
                          "precision mediump float;\n"
                          "varying vec4 v_col;\n"
                          "uniform mat2 u_m;\n"
                          "void main() { gl_FragColor = vec4(u_m * v_col.rg, v_col.b, 1.0); }\n";
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsMat2, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glUseProgram(p);
                      const GLfloat m[4] = {0, 1, 1, 0};
                      glUniformMatrix2fv(glGetUniformLocation(p, "u_m"), 1, GL_FALSE, m);
                      const float c[4] = {0.8f, 0.2f, 0.5f, 1.0f};
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, c), false);
                  }});

    cs.push_back({"blend-reverse-subtract", "glBlendEquation(GL_FUNC_REVERSE_SUBTRACT)",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float a[4] = {0.8f, 0.8f, 0.8f, 1.0f};
                      const float b[4] = {0.25f, 0.5f, 0.0f, 1.0f};
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, a), false);
                      glEnable(GL_BLEND);
                      glBlendFunc(GL_ONE, GL_ONE);
                      glBlendEquation(GL_FUNC_REVERSE_SUBTRACT);
                      drawQuad(p, makeQuad(-1, -1, 0, 0, 0, b), false);
                      glBlendEquation(GL_FUNC_ADD);
                      glDisable(GL_BLEND);
                  }});

    // Stencil, which nothing here covered until the target grew a buffer to
    // hold one. Thirteen glEnable(GL_STENCIL_TEST) sites across seven apps,
    // and three of them attach GL_DEPTH24_STENCIL8_OES to both attachment
    // points -- which is the shape makeTarget builds, so what these measure is
    // the shape the guests use.
    //
    // Every case is two draws: one that writes the stencil and one that is
    // tested against it, with the second covering more of the framebuffer than
    // the first so that "the test did nothing" and "the test did what it was
    // asked" are different pictures.
    cs.push_back({"stencil-equal",
                  "a quad writes 1, a larger one is drawn only where 1 is",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1};
                      const float blue[4] = {0, 0, 1, 1};
                      glEnable(GL_STENCIL_TEST);
                      // Write 1 into the middle, and nothing into the colour
                      // buffer: a stencil pass is normally invisible.
                      glStencilFunc(GL_ALWAYS, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);
                      glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.0f, red), false);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      // And a quad over everything, kept only where the first
                      // one wrote.
                      glStencilFunc(GL_EQUAL, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0.0f, blue), false);
                      glDisable(GL_STENCIL_TEST);
                  }});

    cs.push_back({"stencil-notequal",
                  "the same pair with GL_NOTEQUAL, which is the cut-out",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1};
                      const float green[4] = {0, 1, 0, 1};
                      glEnable(GL_STENCIL_TEST);
                      glStencilFunc(GL_ALWAYS, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);
                      glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.0f, red), false);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      glStencilFunc(GL_NOTEQUAL, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0.0f, green), false);
                      glDisable(GL_STENCIL_TEST);
                  }});

    cs.push_back({"stencil-write-mask",
                  "glStencilMask(0) in front of the write, so the test that "
                  "follows finds nothing",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1};
                      const float blue[4] = {0, 0, 1, 1};
                      glEnable(GL_STENCIL_TEST);
                      glStencilFunc(GL_ALWAYS, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);
                      glStencilMask(0x00);
                      glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.0f, red), false);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      glStencilMask(0xFF);
                      glStencilFunc(GL_EQUAL, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0.0f, blue), false);
                      glDisable(GL_STENCIL_TEST);
                  }});

    cs.push_back({"stencil-incr",
                  "GL_INCR twice over the same pixels, tested for 2, which is "
                  "the operation rather than the reference doing the work",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1};
                      const float white[4] = {1, 1, 1, 1};
                      glEnable(GL_STENCIL_TEST);
                      glStencilFunc(GL_ALWAYS, 0, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_INCR);
                      glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);
                      // Twice over the middle, once over the left half: the
                      // middle ends at 2 and the overlap at 1.
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.0f, red), false);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.0f, red), false);
                      drawQuad(p, makeQuad(-1, -0.5f, 0.0f, 0.5f, 0.0f, red), false);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      glStencilFunc(GL_EQUAL, 2, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0.0f, white), false);
                      glDisable(GL_STENCIL_TEST);
                  }});

    cs.push_back({"stencil-cleared",
                  "the same write, then glClear(GL_STENCIL_BUFFER_BIT), which "
                  "must leave the test finding nothing",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1};
                      const float blue[4] = {0, 0, 1, 1};
                      glEnable(GL_STENCIL_TEST);
                      glStencilFunc(GL_ALWAYS, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);
                      glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.0f, red), false);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      glClearStencil(0);
                      glClear(GL_STENCIL_BUFFER_BIT);
                      glStencilFunc(GL_EQUAL, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0.0f, blue), false);
                      glDisable(GL_STENCIL_TEST);
                  }});

    // The same mask cleared through a scissor box, and with the guest's own
    // stencil test still on and set to keep: GL's clear writes the stencil
    // inside the box whatever the test says. A scissored clear is drawn here
    // (see clearWithQuad), and it drew the colour and the depth and left the
    // stencil -- twelve apps of pass 12 clear all three with a scissor on.
    // Marked across the whole target, then cleared to 0 in the left half only,
    // so a blue draw under GL_EQUAL 1 lands in the right half and nowhere else.
    cs.push_back({"stencil-cleared-scissored",
                  "a stencil mask cleared through a scissor box, with the stencil "
                  "test on and keeping",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1};
                      const float blue[4] = {0, 0, 1, 1};
                      glEnable(GL_STENCIL_TEST);
                      glStencilFunc(GL_ALWAYS, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);
                      glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0.0f, red), false);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      glStencilFunc(GL_EQUAL, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
                      glEnable(GL_SCISSOR_TEST);
                      glScissor(0, 0, kW / 2, kH);
                      glClearStencil(0);
                      glClear(GL_STENCIL_BUFFER_BIT);
                      glDisable(GL_SCISSOR_TEST);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0.0f, blue), false);
                      glDisable(GL_STENCIL_TEST);
                  }});

    cs.push_back({"stencil-func-mask",
                  "a comparison mask that hides the bit the write set, so "
                  "GL_EQUAL 1 matches nothing and GL_EQUAL 0 matches all",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float red[4] = {1, 0, 0, 1};
                      const float green[4] = {0, 1, 0, 1};
                      glEnable(GL_STENCIL_TEST);
                      glStencilFunc(GL_ALWAYS, 1, 0xFF);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);
                      glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0.0f, red), false);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                      // 0xFE hides bit zero, which is the only bit set.
                      glStencilFunc(GL_EQUAL, 1, 0xFE);
                      glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0.0f, green), false);
                      glDisable(GL_STENCIL_TEST);
                  }});

    cs.push_back({"depth-test", "two overlapping quads with GL_LESS",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glEnable(GL_DEPTH_TEST);
                      glDepthFunc(GL_LESS);
                      const float near_red[4] = {1, 0, 0, 1};
                      const float far_blue[4] = {0, 0, 1, 1};
                      drawQuad(p, makeQuad(-1, -1, 0.5f, 0.5f, -0.5f, near_red), false);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 1, 1, 0.5f, far_blue), false);
                      glDisable(GL_DEPTH_TEST);
                  }});

    cs.push_back({"depth-mask", "the same pair with depth writes off",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glEnable(GL_DEPTH_TEST);
                      glDepthFunc(GL_LESS);
                      glDepthMask(GL_FALSE);
                      const float near_red[4] = {1, 0, 0, 1};
                      const float far_blue[4] = {0, 0, 1, 1};
                      drawQuad(p, makeQuad(-1, -1, 0.5f, 0.5f, -0.5f, near_red), false);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 1, 1, 0.5f, far_blue), false);
                      glDepthMask(GL_TRUE);
                      glDisable(GL_DEPTH_TEST);
                  }});

    cs.push_back({"cull-face", "GL_BACK culling with both windings drawn",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glEnable(GL_CULL_FACE);
                      glCullFace(GL_BACK);
                      glFrontFace(GL_CCW);
                      const float green[4] = {0, 1, 0, 1};
                      const float red2[4] = {1, 0, 0, 1};
                      // Counter-clockwise: kept.
                      Quad a = makeQuad(-1, -1, 0, 0, 0, green);
                      drawQuad(p, a, false);
                      // The same quad wound the other way -- the second and
                      // third vertex of each triangle exchanged -- so it faces
                      // away and is dropped.
                      Quad b = makeQuad(0, 0, 1, 1, 0, red2);
                      for (int t = 0; t < 2; ++t) {
                          for (int k = 0; k < 3; ++k) {
                              float tmp = b.pos[t * 9 + 3 + k];
                              b.pos[t * 9 + 3 + k] = b.pos[t * 9 + 6 + k];
                              b.pos[t * 9 + 6 + k] = tmp;
                          }
                      }
                      drawQuad(p, b, false);
                      glDisable(GL_CULL_FACE);
                  }});

    cs.push_back({"colour-mask", "glColorMask with the green channel switched off",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glColorMask(GL_TRUE, GL_FALSE, GL_TRUE, GL_TRUE);
                      drawQuad(p, makeQuad(-1, -1, 0, 0, 0, white), false);
                      glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                  }});

    cs.push_back({"viewport", "a draw through a viewport smaller than the target",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glViewport(16, 8, 32, 16);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), false);
                      glViewport(0, 0, kW, kH);
                  }});

    cs.push_back({"scissor-draw", "a full-target draw clipped by a scissor box",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glEnable(GL_SCISSOR_TEST);
                      glScissor(8, 24, 40, 16);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), false);
                      glDisable(GL_SCISSOR_TEST);
                  }});

    cs.push_back({"texture-nearest", "a 2x2 texture sampled NEAREST across a quad",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = checkerTexture();
                      glActiveTexture(GL_TEXTURE0);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), true);
                  }});

    cs.push_back({"texture-linear", "the same texture sampled LINEAR",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = checkerTexture();
                      glBindTexture(GL_TEXTURE_2D, t);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), true);
                  }});

    cs.push_back({"texture-repeat", "GL_REPEAT with coordinates running to 2.0",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = checkerTexture();
                      glBindTexture(GL_TEXTURE_2D, t);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_REPEAT);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_REPEAT);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      Quad q = makeQuad(-1, -1, 1, 1, 0, white);
                      for (float& v : q.uv) v *= 2.0f;
                      drawQuad(p, q, true);
                  }});

    cs.push_back({"texture-incomplete-es2",
                  "sampling a bound name with no image; ES 2.0 says opaque black",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glBindTexture(GL_TEXTURE_2D, t);  // never given an image
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      // Over a colour, so that "sampled black" and "texturing
                      // was skipped" are two different pictures rather than two
                      // shades of the same one.
                      glClearColor(0.0f, 0.0f, 0.5f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), true);
                  }});

    cs.push_back({"texture-subimage", "glTexSubImage2D over part of an uploaded texture",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glBindTexture(GL_TEXTURE_2D, t);
                      std::vector<uint8_t> base(4 * 4 * 4, 40);
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, GL_RGBA,
                                   GL_UNSIGNED_BYTE, base.data());
                      const uint8_t patch[2 * 2 * 4] = {255, 0, 0, 255, 0, 255, 0, 255,
                                                        0, 0, 255, 255, 255, 255, 0, 255};
                      glTexSubImage2D(GL_TEXTURE_2D, 0, 1, 1, 2, 2, GL_RGBA,
                                      GL_UNSIGNED_BYTE, patch);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), true);
                  }});

    // GL_BGRA_EXT into a texture that was made GL_RGBA with no pixels, which
    // APPLE_texture_format_BGRA8888 allows: both spell one internal format.
    // A runtime that composes its stage on the processor uploads every frame
    // this way. The patch is red as BGRA bytes -- 00 00 ff ff -- over the
    // middle of a texture first filled grey through the spelling it was made
    // with, so an arm that drops the upload shows grey there and one that
    // stores the bytes unswapped shows blue. The second texture is the
    // reverse, made GL_BGRA_EXT and patched as RGBA, on the right half.
    cs.push_back({"texsubimage-bgra-into-rgba",
                  "glTexSubImage2D with GL_BGRA_EXT into a GL_RGBA texture, and "
                  "GL_RGBA into one made GL_BGRA_EXT",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const std::vector<uint8_t> grey(4 * 4 * 4, 128);
                      // Red, in each spelling.
                      uint8_t as_bgra[2 * 2 * 4], as_rgba[2 * 2 * 4];
                      for (int i = 0; i < 4; ++i) {
                          const uint8_t b[4] = {0, 0, 255, 255}, r[4] = {255, 0, 0, 255};
                          memcpy(as_bgra + 4 * i, b, 4);
                          memcpy(as_rgba + 4 * i, r, 4);
                      }
                      glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      GLuint t[2] = {0, 0};
                      glGenTextures(2, t);
                      for (int i = 0; i < 2; ++i) {
                          const GLenum made = i == 0 ? GL_RGBA : GL_BGRA_EXT;
                          const GLenum patched = i == 0 ? GL_BGRA_EXT : GL_RGBA;
                          glBindTexture(GL_TEXTURE_2D, t[i]);
                          glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, made,
                                       GL_UNSIGNED_BYTE, nullptr);
                          glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 4, 4, made,
                                          GL_UNSIGNED_BYTE, grey.data());
                          while (glGetError() != GL_NO_ERROR) {}
                          glTexSubImage2D(GL_TEXTURE_2D, 0, 1, 1, 2, 2, patched,
                                          GL_UNSIGNED_BYTE, i == 0 ? as_bgra : as_rgba);
                          NSLog(@"ios32: gldiff: texsubimage-bgra-into-rgba (%s arm): a %#x "
                                @"patch into a %#x texture raised %#x",
                                cx.metal ? "metal" : "gl", patched, made, glGetError());
                          glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                          glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                          glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                          glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                          const float x0 = i == 0 ? -1.0f : 0.0f;
                          drawQuad(p, makeQuad(x0, -1, x0 + 1, 1, 0, white), true);
                      }
                  }});

    // The limits a runtime reads before it makes a 3D context: the texture
    // size, the renderbuffer size and GL_MAX_VIEWPORT_DIMS, which is two
    // values. One takes the smallest of the four and gives up under 2048. The
    // numbers are a device's and need not be the same on both arms, so the
    // picture says only what that runtime asks: four boxes along the bottom,
    // 16 pixels each, white when the value is 2048 or more -- texture,
    // renderbuffer, viewport width, viewport height -- and the log has the
    // numbers. The pair is asked for into words set to -1, so a get that
    // writes one of them, or neither, shows.
    cs.push_back({"max-viewport-dims",
                  "GL_MAX_VIEWPORT_DIMS beside GL_MAX_TEXTURE_SIZE and "
                  "GL_MAX_RENDERBUFFER_SIZE: two values, each 2048 or more",
                  [](Ctx& cx) {
                      GLint tex = -1, rb = -1, dims[2] = {-1, -1};
                      GLfloat fdims[2] = {-1.0f, -1.0f};
                      while (glGetError() != GL_NO_ERROR) {}
                      glGetIntegerv(GL_MAX_TEXTURE_SIZE, &tex);
                      glGetIntegerv(GL_MAX_RENDERBUFFER_SIZE, &rb);
                      glGetIntegerv(GL_MAX_VIEWPORT_DIMS, dims);
                      glGetFloatv(GL_MAX_VIEWPORT_DIMS, fdims);
                      NSLog(@"ios32: gldiff: max-viewport-dims (%s arm): texture %d, "
                            @"renderbuffer %d, viewport %d x %d (as floats %g x %g), raised %#x",
                            cx.metal ? "metal" : "gl", tex, rb, dims[0], dims[1],
                            (double)fdims[0], (double)fdims[1], glGetError());
                      glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      glEnable(GL_SCISSOR_TEST);
                      const bool enough[4] = {tex >= 2048, rb >= 2048,
                                              dims[0] >= 2048 && fdims[0] >= 2048.0f,
                                              dims[1] >= 2048 && fdims[1] >= 2048.0f};
                      for (int i = 0; i < 4; ++i) {
                          glScissor(16 * i, 0, 16, 8);
                          const float v = enough[i] ? 1.0f : 0.0f;
                          glClearColor(v, v, v, 1.0f);
                          glClear(GL_COLOR_BUFFER_BIT);
                      }
                      glDisable(GL_SCISSOR_TEST);
                  }});

    // The single- and two-channel formats, which metal_gl.mm stopped widening
    // to RGBA8 and now hands to Metal as R8Unorm and RG8Unorm with a texture
    // swizzle. The swizzle is the whole of the claim -- that the hardware reads
    // (r,r,r,1) and (r,r,r,g) where a loop used to write those bytes out -- and
    // it is a claim about a device, so it is made here where a device answers
    // it. A guest's movie is three or four GL_LUMINANCE planes a frame.
    //
    // GL_ALPHA is deliberately not here. This side reads it as (1,1,1,a) and ES
    // 2.0 says (0,0,0,a); the white is what makes menu text uploaded as
    // GL_ALPHA readable under ES 1.1 MODULATE and is a knowing departure from
    // the driver, so a case comparing the two would report a disagreement that
    // is already understood and already written down -- see swizzleFor in
    // metal_gl.mm.
    cs.push_back({"texture-luminance", "a GL_LUMINANCE texture, which is (l,l,l,1)",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glBindTexture(GL_TEXTURE_2D, t);
                      // Tight rows, which is the arm that hands the guest's own
                      // bytes straight to Metal with no staging copy at all.
                      glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
                      const uint8_t lum[2 * 2] = {0, 90, 180, 255};
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_LUMINANCE, 2, 2, 0, GL_LUMINANCE,
                                   GL_UNSIGNED_BYTE, lum);
                      glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), true);
                  }});

    cs.push_back({"texture-luminance-padded",
                  "the same, with GL_UNPACK_ALIGNMENT padding every row",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glBindTexture(GL_TEXTURE_2D, t);
                      // Two texels a row at the default alignment of four, so
                      // each row is two bytes of picture and two of padding --
                      // the arm that has to copy row by row rather than hand the
                      // pointer over. The padding is a value the picture would
                      // show if it were ever read as a texel.
                      const uint8_t lum[2 * 4] = {0, 90, 7, 7, 180, 255, 7, 7};
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_LUMINANCE, 2, 2, 0, GL_LUMINANCE,
                                   GL_UNSIGNED_BYTE, lum);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), true);
                  }});

    cs.push_back({"texture-luminance-alpha",
                  "a GL_LUMINANCE_ALPHA texture, which is (l,l,l,a)",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
                      const uint8_t la[2 * 2 * 2] = {255, 255, 200, 160, 120, 80, 40, 0};
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_LUMINANCE_ALPHA, 2, 2, 0,
                                   GL_LUMINANCE_ALPHA, GL_UNSIGNED_BYTE, la);
                      glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      // Over a colour, because the alpha half of the answer is
                      // only visible where something shows through it.
                      glEnable(GL_BLEND);
                      glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                      glClearColor(0.0f, 0.0f, 0.6f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), true);
                      glDisable(GL_BLEND);
                  }});

    // The ordering guarantee writeTexture exists for, which no other case asks
    // about: a sub-image written into a texture *after* a draw that samples it
    // has already been issued. GL says the first draw reads what was there when
    // it was issued and the second reads the new texels, and metal_gl.mm used to
    // keep that promise by committing the command buffer and waiting for the GPU
    // -- a full round trip on the main thread, three or four times a movie
    // frame. It now stages the texels and blits them in, which puts the write
    // between the two draws on the GPU's own timeline instead. If that ordering
    // is wrong, the left half of this picture is the wrong colour.
    cs.push_back({"texture-subimage-between-draws",
                  "a partial upload issued between two draws that sample the texture",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glBindTexture(GL_TEXTURE_2D, t);
                      std::vector<uint8_t> base(4 * 4 * 4, 40);
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, GL_RGBA,
                                   GL_UNSIGNED_BYTE, base.data());
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      // Left half now, out of the flat grey.
                      drawQuad(p, makeQuad(-1, -1, 0, 1, 0, white), true);
                      // ...and the same texels replaced under it, in part, so a
                      // write that lands too early shows in the left half and a
                      // write that lands too late shows in the right one.
                      const uint8_t patch[2 * 2 * 4] = {255, 0, 0, 255, 0, 255, 0, 255,
                                                        0, 0, 255, 255, 255, 255, 0, 255};
                      glTexSubImage2D(GL_TEXTURE_2D, 0, 1, 1, 2, 2, GL_RGBA,
                                      GL_UNSIGNED_BYTE, patch);
                      drawQuad(p, makeQuad(0, -1, 1, 1, 0, white), true);
                  }});

    cs.push_back({"vertex-buffer", "the same quad out of a VBO rather than a client array",
                  [red](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      Quad q = makeQuad(-1, -1, 0, 0, 0, red);
                      GLuint vb = 0;
                      glGenBuffers(1, &vb);
                      glBindBuffer(GL_ARRAY_BUFFER, vb);
                      glBufferData(GL_ARRAY_BUFFER, sizeof q.pos, q.pos, GL_STATIC_DRAW);
                      glUseProgram(p);
                      glEnableVertexAttribArray(0);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, nullptr);
                      glDisableVertexAttribArray(1);
                      glVertexAttrib4f(1, 1, 0, 0, 1);
                      glDrawArrays(GL_TRIANGLES, 0, 6);
                      glBindBuffer(GL_ARRAY_BUFFER, 0);
                  }});

    cs.push_back({"draw-elements", "an indexed draw out of a client-side index array",
                  [red](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float pos[4][3] = {
                          {-1, -1, 0}, {0, -1, 0}, {-1, 0, 0}, {0, 0, 0}};
                      const uint16_t ix[6] = {0, 1, 2, 1, 3, 2};
                      glUseProgram(p);
                      glEnableVertexAttribArray(0);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, pos);
                      glDisableVertexAttribArray(1);
                      glVertexAttrib4f(1, red[0], red[1], red[2], red[3]);
                      glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, ix);
                  }});

    cs.push_back({"byte-colours",
                  "an unsigned-byte colour array, normalised, which is what a sprite "
                  "renderer sends",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      float pos[18];
                      quad(pos, -1, -1, 1, 1, 0);
                      const uint8_t col[6][4] = {{255, 0, 0, 255},   {0, 255, 0, 255},
                                                 {0, 0, 255, 255},   {0, 255, 0, 255},
                                                 {255, 255, 0, 255}, {0, 0, 255, 255}};
                      glUseProgram(p);
                      glEnableVertexAttribArray(0);
                      glEnableVertexAttribArray(1);
                      glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, pos);
                      glVertexAttribPointer(1, 4, GL_UNSIGNED_BYTE, GL_TRUE, 0, col);
                      glDrawArrays(GL_TRIANGLES, 0, 6);
                  }});

    cs.push_back({"clear-after-draw",
                  "a clear issued after a draw, which is the order that makes the "
                  "draw disappear",
                  [red](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      drawQuad(p, makeQuad(-1, -1, 0, 0, 0, red), false);
                      glClearColor(0.0f, 0.5f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                  }});

    cs.push_back({"copy-tex-subimage",
                  "glCopyTexSubImage2D out of the framebuffer and back onto a quad, "
                  "which is how an app of this era takes its own screenshot",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint flat = buildProgram(kVs, kFsColour, &log);
                      GLuint tex_prog = buildProgram(kVs, kFsTexture, &log);
                      if (!flat || !tex_prog) {
                          cx.refuse("the program would not link: " + log);
                          return;
                      }
                      const float orange[4] = {1.0f, 0.5f, 0.0f, 1.0f};
                      drawQuad(flat, makeQuad(-1, -1, 0, 0, 0, orange), false);
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glBindTexture(GL_TEXTURE_2D, t);
                      std::vector<uint8_t> zero(16 * 16 * 4, 0);
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 16, 16, 0, GL_RGBA,
                                   GL_UNSIGNED_BYTE, zero.data());
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 8, 8, 16, 16);
                      glUseProgram(tex_prog);
                      glUniform1i(glGetUniformLocation(tex_prog, "u_tex"), 0);
                      drawQuad(tex_prog, makeQuad(0, 0, 1, 1, 0, white), true);
                  }});

    cs.push_back({"texture-mipmap",
                  "glGenerateMipmap and a quad small enough to need the small levels",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glBindTexture(GL_TEXTURE_2D, t);
                      // A 16x16 chequerboard, which is the pattern whose small
                      // levels say most about how they were made.
                      std::vector<uint8_t> px(16 * 16 * 4);
                      for (int y = 0; y < 16; ++y) {
                          for (int x = 0; x < 16; ++x) {
                              uint8_t v = ((x ^ y) & 1) ? 255 : 0;
                              uint8_t* q = &px[(y * 16 + x) * 4];
                              q[0] = v;
                              q[1] = (uint8_t)(255 - v);
                              q[2] = v;
                              q[3] = 255;
                          }
                      }
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 16, 16, 0, GL_RGBA,
                                   GL_UNSIGNED_BYTE, px.data());
                      glGenerateMipmap(GL_TEXTURE_2D);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER,
                                      GL_LINEAR_MIPMAP_LINEAR);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      // A quarter of the target, with the whole texture on it:
                      // sixteen texels per pixel, so the sample comes from a
                      // level that was generated rather than uploaded.
                      drawQuad(p, makeQuad(-1, -1, -0.5f, -0.5f, 0, white), true);
                  }});

    cs.push_back({"polygon-offset",
                  "two coplanar quads separated only by glPolygonOffset, which is how "
                  "a decal is put on a surface",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      glEnable(GL_DEPTH_TEST);
                      glDepthFunc(GL_LESS);
                      const float grey[4] = {0.5f, 0.5f, 0.5f, 1};
                      const float cyan[4] = {0, 1, 1, 1};
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, grey), false);
                      glEnable(GL_POLYGON_OFFSET_FILL);
                      glPolygonOffset(-1.0f, -1.0f);
                      drawQuad(p, makeQuad(-0.5f, -0.5f, 0.5f, 0.5f, 0, cyan), false);
                      glDisable(GL_POLYGON_OFFSET_FILL);
                      glDisable(GL_DEPTH_TEST);
                  }});

    // GL_OES_depth_texture read the plain way. A second framebuffer has a
    // colour texture and a depth texture; two quads go into it at window depth
    // 0.25 and 0.75 and a third of it is left at the clear's 1.0; then the
    // depth texture is drawn onto the target through an ordinary sampler2D.
    // The picture is the depth as a grey, which is what the extension says a
    // texture2D of one answers -- a luminance -- and what a depth of field
    // reads. Bound as nothing at all, it is black.
    cs.push_back({"depth-texture-sampled",
                  "a depth texture drawn into, then read through a plain sampler2D",
                  [](Ctx& cx) {
                      std::string log;
                      GLuint flat = buildProgram(kVs, kFsColour, &log);
                      GLuint textured = buildProgram(kVs, kFsTexture, &log);
                      if (!flat || !textured) {
                          cx.refuse("the program would not link: " + log);
                          return;
                      }
                      GLuint colour = 0, fbo = 0, depth = 0;
                      if (!renderToTexture(&colour, &fbo, 32)) {
                          cx.refuse("the second framebuffer is not complete");
                          return;
                      }
                      glGenTextures(1, &depth);
                      glBindTexture(GL_TEXTURE_2D, depth);
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_DEPTH_COMPONENT, 32, 32, 0,
                                   GL_DEPTH_COMPONENT, GL_UNSIGNED_SHORT, nullptr);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      glBindTexture(GL_TEXTURE_2D, 0);
                      glFramebufferTexture2D(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_TEXTURE_2D,
                                             depth, 0);
                      if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
                          cx.refuse("a framebuffer with a depth texture is not complete");
                          return;
                      }
                      glClearDepthf(1.0f);
                      glClear(GL_DEPTH_BUFFER_BIT);
                      glEnable(GL_DEPTH_TEST);
                      glDepthFunc(GL_LESS);
                      const float white[4] = {1, 1, 1, 1};
                      // NDC z of -0.5 and 0.5 are window depths 0.25 and 0.75.
                      drawQuad(flat, makeQuad(-1, -1, -0.25f, 1, -0.5f, white), false);
                      drawQuad(flat, makeQuad(-0.25f, -1, 0.5f, 1, 0.5f, white), false);
                      glDisable(GL_DEPTH_TEST);
                      backToTarget(cx);
                      glActiveTexture(GL_TEXTURE0);
                      glBindTexture(GL_TEXTURE_2D, depth);
                      glUseProgram(textured);
                      glUniform1i(glGetUniformLocation(textured, "u_tex"), 0);
                      drawQuad(textured, makeQuad(-1, -1, 1, 1, 0, white), true);
                  }});

    // Texture name zero: each context's default texture object, which takes an
    // image and parameters and is sampled like one glGenTextures named. A
    // guest with one picture to draw may never generate a name at all. The
    // sub-image replaces the red texel with white, so both the upload and the
    // update are in the picture; and the quadrants are read back, because an
    // arm that refused the upload draws opaque black and nothing else here
    // would say which of the two arms is the one that is wrong.
    cs.push_back({"default-texture-sampled",
                  "an image given to texture name zero and sampled, no name generated",
                  [white](Ctx& cx) {
                      std::string log;
                      GLuint p = buildProgram(kVs, kFsTexture, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const uint8_t texels[16] = {255, 0,   0,   255,
                                                  0,   255, 0,   255,
                                                  0,   0,   255, 255,
                                                  255, 255, 0,   255};
                      const uint8_t one[4] = {255, 255, 255, 255};
                      glActiveTexture(GL_TEXTURE0);
                      glBindTexture(GL_TEXTURE_2D, 0);
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA,
                                   GL_UNSIGNED_BYTE, texels);
                      glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 1, 1, GL_RGBA,
                                      GL_UNSIGNED_BYTE, one);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      if (GLenum e = glGetError()) {
                          cx.refuse("texture zero refused its image with " + std::to_string(e));
                          return;
                      }
                      GLint minf = 0;
                      glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, &minf);
                      if (minf != GL_NEAREST) {
                          cx.refuse("texture zero did not keep its filter");
                          return;
                      }
                      // A name generated now is still one: zero is not a name
                      // glGenTextures hands out, and deleting it does nothing.
                      GLuint first = 0, zero = 0;
                      glGenTextures(1, &first);
                      glDeleteTextures(1, &zero);
                      if (first == 0) { cx.refuse("glGenTextures answered zero"); return; }
                      glDeleteTextures(1, &first);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, white), true);
                      std::vector<uint8_t> px(size_t(kW) * kH * 4);
                      glReadPixels(0, 0, kW, kH, GL_RGBA, GL_UNSIGNED_BYTE, px.data());
                      std::set<uint32_t> seen;
                      for (int y : {16, 48})
                          for (int x : {16, 48}) {
                              uint32_t c;
                              memcpy(&c, &px[(size_t(y) * kW + x) * 4], 4);
                              seen.insert(c);
                          }
                      if (seen.size() != 4 || !seen.count(0xffffffffu))
                          cx.refuse("the quad's four quadrants are " +
                                    std::to_string(seen.size()) +
                                    " colour(s): texture zero was not sampled as uploaded");
                  }});
