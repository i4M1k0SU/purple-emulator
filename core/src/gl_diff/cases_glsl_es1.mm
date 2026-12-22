// Part of core/src/gl_diff.mm: buildCases(): the GLSL the translator has to keep, and ES 1.1 through the shim.
    // ---- the GLSL the translator has to keep, in the shapes guests write it
    //
    // Everything above builds its programs out of kVs and kFsColour, which are
    // written the way this file's author writes GLSL. The two below are written
    // the way Unity's shader compiler writes it, and each one is a program the
    // Metal arm refused to link until now: a UI shader ('Unlit/Transparent
    // Colored') and a post-processing shader ('Hidden/FXAA3'), reduced to the
    // one construct that stopped each.
    //
    // Both are pictures rather than link checks on purpose. A translation that
    // compiles and computes something else is the failure this harness exists
    // for, and the GL driver is the only thing that knows what the answer is.

    // A file-scope variable, assigned in main() and read back. GLSL gives it no
    // linkage and zero-initialises it; MSL has no such thing, and putting it in
    // the `constant` address space -- where it used to go, alongside the real
    // constants -- is a compile error the moment it has no initialiser, and a
    // wrong answer if it has one, since `constant` may not be assigned to.
    //
    // Written one component at a time and read back as a whole, which is what
    // makes it a variable rather than an expression: a backend that turned the
    // two assignments into two temporaries loses the first of them.
    //
    // Every component is written before it is read. What an *unwritten* global
    // holds is worth knowing and is not asked here -- the two arms would have
    // to agree about it, and this harness has no business deciding a question
    // the shading language leaves to the implementation.
    cs.push_back({"glsl-mutable-global",
                  "a file-scope variable written in main(), the way Unity's compiler "
                  "emits one",
                  [](Ctx& cx) {
                      static const char* vs =
                          "attribute vec3 a_pos;\n"
                          "attribute vec4 a_col;\n"
                          "vec2 tmpvar_1;\n"
                          "varying vec4 v_col;\n"
                          "void main() {\n"
                          "  tmpvar_1.x = a_col.g;\n"
                          "  tmpvar_1.y = a_col.r;\n"
                          "  v_col = vec4(tmpvar_1.y, tmpvar_1.x, 0.0, 1.0);\n"
                          "  gl_Position = vec4(a_pos, 1.0);\n"
                          "}\n";
                      std::string log;
                      GLuint p = buildProgram(vs, kFsColour, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      // Two channels that differ, so that a translation which
                      // kept the variable but lost the order of the writes is a
                      // different colour rather than the same one; and two
                      // quads, so the framebuffer is not one flat colour that
                      // an arm drawing nothing at all could also have produced.
                      const float ochre[4] = {0.25f, 0.75f, 0, 1};
                      const float slate[4] = {0.75f, 0.25f, 0, 1};
                      drawQuad(p, makeQuad(-1, -1, 0, 1, 0, ochre), false);
                      drawQuad(p, makeQuad(0, -1, 1, 1, 0, slate), false);
                  }});

    // The same variable reached from a helper function rather than from main().
    // MSL free functions cannot see any global at all, so this one travels as a
    // `thread&` parameter -- and the whole question is whether what the helper
    // writes is the variable main() then reads, or a copy of it.
    cs.push_back({"glsl-mutable-global-in-helper",
                  "a helper function assigning a file-scope variable main() reads back",
                  [](Ctx& cx) {
                      static const char* fs =
                          "precision mediump float;\n"
                          "varying vec4 v_col;\n"
                          "vec3 acc_1;\n"
                          "void take(float g) { acc_1 = vec3(0.0, g, 0.0); }\n"
                          "void main() {\n"
                          "  take(v_col.g);\n"
                          "  gl_FragColor = vec4(acc_1, 1.0);\n"
                          "}\n";
                      std::string log;
                      GLuint p = buildProgram(kVs, fs, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      const float green[4] = {0, 1, 0, 1};
                      const float dim[4] = {0, 0.3f, 0, 1};
                      drawQuad(p, makeQuad(-1, -1, 0, 1, 0, green), false);
                      drawQuad(p, makeQuad(0, -1, 1, 1, 0, dim), false);
                  }});

    // Identifiers GLSL ES 1.00 does not reserve and Metal does. Unity's
    // compiler writes `impl_texture2DLodEXT(sampler2D sampler, ...)`, and
    // `sampler` is a type in MSL: the emitted signature read
    // `texture2d<float> sampler, sampler sampler_smp` and Metal refused it. A
    // uniform named `constant` and a local named `device` are the same fault in
    // the two other places a name is emitted -- the uniform struct and a
    // declaration -- and all three have to keep their GLSL spellings on the way
    // out, because glGetUniformLocation is asked for them by name.
    cs.push_back({"glsl-metal-reserved-names",
                  "a sampler parameter named `sampler`, a uniform named `constant` "
                  "and a local named `device`",
                  [](Ctx& cx) {
                      static const char* fs =
                          "precision mediump float;\n"
                          "varying vec4 v_col;\n"
                          "varying vec2 v_uv;\n"
                          "uniform sampler2D u_tex;\n"
                          "uniform vec4 constant;\n"
                          "vec4 fetch(sampler2D sampler, vec2 coord) {\n"
                          "  return texture2D(sampler, coord);\n"
                          "}\n"
                          "void main() {\n"
                          "  vec4 device = fetch(u_tex, v_uv);\n"
                          "  gl_FragColor = device * v_col * constant;\n"
                          "}\n";
                      std::string log;
                      GLuint p = buildProgram(kVs, fs, &log);
                      if (!p) { cx.refuse("the program would not link: " + log); return; }
                      GLuint t = checkerTexture();
                      glActiveTexture(GL_TEXTURE0);
                      glBindTexture(GL_TEXTURE_2D, t);
                      glUseProgram(p);
                      glUniform1i(glGetUniformLocation(p, "u_tex"), 0);
                      // Asked for by its GLSL name, which is the half of the
                      // fix a compile check cannot see: the emitted MSL calls
                      // this member something else and the guest must not have
                      // to know that.
                      GLint loc = glGetUniformLocation(p, "constant");
                      if (loc < 0) { cx.refuse("the uniform `constant` has no location"); return; }
                      const float scale[4] = {1.0f, 0.5f, 1.0f, 1.0f};
                      glUniform4fv(loc, 1, scale);
                      const float full[4] = {1, 1, 1, 1};
                      drawQuad(p, makeQuad(-1, -1, 1, 1, 0, full), true);
                  }});

    // ---- ES 1.1, through the shim, the way a guest of 2009 reaches it

    cs.push_back({"ff-flat-quad", "glOrthof, a vertex array and glColor4f",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f",
                             {f2u(1.0f), f2u(0.5f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-colour-array", "GL_COLOR_ARRAY, one colour per corner",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      uint32_t col = cx.putf({1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1,
                                              1, 1, 0, 1});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glEnableClientState", {kGlColorArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColorPointer", {4, GL_FLOAT, 0, col});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-push-pop", "a translate inside glPushMatrix/glPopMatrix",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = ffQuadPositions(cx, 0, 0, 16, 16);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glPushMatrix", {});
                      cx.gl1("_glTranslatef", {f2u(8.0f), f2u(8.0f), f2u(0.0f)});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      cx.gl1("_glPopMatrix", {});
                      // Back where it was: this one must land at the origin.
                      cx.gl1("_glTranslatef", {f2u(32.0f), f2u(32.0f), f2u(0.0f)});
                      cx.gl1("_glColor4f", {f2u(0.0f), f2u(0.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-rotate-scale", "glRotatef and glScalef on the modelview stack",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = ffQuadPositions(cx, -8, -8, 8, 8);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glTranslatef", {f2u(32.0f), f2u(32.0f), f2u(0.0f)});
                      cx.gl1("_glRotatef",
                             {f2u(30.0f), f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glScalef", {f2u(2.0f), f2u(1.5f), f2u(1.0f)});
                      cx.gl1("_glColor4f", {f2u(0.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    // The 16.16 fixed-point forms, which the bridge converts and then hands to
    // the float forms. The driver cannot be the oracle for the conversion --
    // both arms run the same one -- so the case is its own: the float picture
    // is read back, the framebuffer cleared, and the fixed picture drawn over
    // it. A conversion that is off by a bit is a refusal that says so in the
    // table, and the picture the arms compare is the fixed one.
    cs.push_back({"ff-fixed-forms",
                  "glTranslatex, glRotatex, glScalex and glColor4x draw what their "
                  "float forms draw, and glGetFixedv reads the colour back",
                  [](Ctx& cx) {
                      constexpr uint32_t kOne = 0x10000;
                      auto draw = [&cx](bool fixed) {
                          ffBegin(cx);
                          uint32_t pos = ffQuadPositions(cx, -8, -8, 8, 8);
                          cx.gl1("_glEnableClientState", {kGlVertexArray});
                          cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                          if (fixed) {
                              cx.gl1("_glTranslatex", {32 * kOne, 32 * kOne, 0});
                              cx.gl1("_glRotatex", {30 * kOne, 0, 0, kOne});
                              cx.gl1("_glScalex", {2 * kOne, kOne + kOne / 2, kOne});
                              cx.gl1("_glColor4x", {0, kOne, kOne / 2, kOne});
                          } else {
                              cx.gl1("_glTranslatef",
                                     {f2u(32.0f), f2u(32.0f), f2u(0.0f)});
                              cx.gl1("_glRotatef",
                                     {f2u(30.0f), f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                              cx.gl1("_glScalef", {f2u(2.0f), f2u(1.5f), f2u(1.0f)});
                              cx.gl1("_glColor4f",
                                     {f2u(0.0f), f2u(1.0f), f2u(0.5f), f2u(1.0f)});
                          }
                          cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      };
                      draw(false);
                      std::vector<uint8_t> by_float(size_t(kW) * kH * 4);
                      glReadPixels(0, 0, kW, kH, GL_RGBA, GL_UNSIGNED_BYTE,
                                   by_float.data());
                      glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
                      glClear(GL_COLOR_BUFFER_BIT);
                      draw(true);
                      std::vector<uint8_t> by_fixed(by_float.size());
                      glReadPixels(0, 0, kW, kH, GL_RGBA, GL_UNSIGNED_BYTE,
                                   by_fixed.data());
                      int differ = 0;
                      for (size_t i = 0; i < by_float.size(); i += 4)
                          if (memcmp(&by_float[i], &by_fixed[i], 4)) ++differ;
                      if (differ) {
                          cx.refuse(std::to_string(differ) +
                                    " pixels of the fixed picture differ from the "
                                    "float one");
                          return;
                      }
                      uint32_t got = cx.heap->alloc(16);
                      cx.gl1("_glGetFixedv", {0x0B00 /* GL_CURRENT_COLOR */, got});
                      const uint32_t want[] = {0, kOne, kOne / 2, kOne};
                      for (int i = 0; i < 4; ++i) {
                          uint32_t v = cx.memory->read<uint32_t>(got + 4 * i);
                          if (v != want[i]) {
                              char why[96];
                              snprintf(why, sizeof why,
                                       "glGetFixedv(GL_CURRENT_COLOR)[%d] is %08x, "
                                       "not %08x",
                                       i, v, want[i]);
                              cx.refuse(why);
                              return;
                          }
                      }
                  }});

    // gl_PointSize, which the fixed-function shader writes from glPointSize.
    // Without it a point is whatever size the backend defaults to -- one pixel
    // on the driver, and on Metal whatever the translated shader leaves -- and
    // the two arms would agree only by accident.
    cs.push_back({"ff-point-size", "three GL_POINTS at glPointSize(9) and glPointSizex(5)",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = cx.putf({12.5f, 12.5f, 32.5f, 40.5f, 50.5f, 20.5f});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(0.8f), f2u(0.2f), f2u(1.0f)});
                      cx.gl1("_glPointSize", {f2u(9.0f)});
                      cx.gl1("_glDrawArrays", {GL_POINTS, 0, 2});
                      cx.gl1("_glPointSizex", {5 * 0x10000});
                      cx.gl1("_glDrawArrays", {GL_POINTS, 2, 1});
                  }});

    // glDrawRangeElements, which the bridge answers as glDrawElements with a
    // client-side index array, so that it is read through the same clipping.
    cs.push_back({"ff-draw-range-elements",
                  "a quad as two indexed triangles through glDrawRangeElements",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = ffQuadPositions(cx, 8, 16, 56, 48);
                      const uint16_t idx[6] = {0, 1, 2, 2, 1, 3};
                      uint32_t ix = cx.put(idx, sizeof idx);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f", {f2u(0.3f), f2u(0.9f), f2u(0.4f), f2u(1.0f)});
                      cx.gl1("_glDrawRangeElements",
                             {GL_TRIANGLES, 0, 3, 6, GL_UNSIGNED_SHORT, ix});
                  }});

    // The four texture environments, each with a vertex colour that is not
    // white -- which is the only way modulate, replace, decal and add are four
    // different pictures rather than one.
    struct EnvCase { const char* name; GLenum env; };
    const EnvCase envs[] = {{"ff-texenv-modulate", kGlModulate},
                            {"ff-texenv-replace", kGlReplace},
                            {"ff-texenv-decal", kGlDecal},
                            {"ff-texenv-add", kGlAdd}};
    for (const EnvCase& e : envs) {
        GLenum env = e.env;
        cs.push_back({e.name, "glTexEnvi(GL_TEXTURE_ENV_MODE) over a 2x2 texture",
                      [env](Ctx& cx) {
                          ffBegin(cx);
                          GLuint t = checkerTexture(true);
                          glActiveTexture(GL_TEXTURE0);
                          glBindTexture(GL_TEXTURE_2D, t);
                          uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                          uint32_t uv = ffQuadTexcoords(cx);
                          cx.gl1("_glEnable", {kGlTexture2D});
                          cx.gl1("_glTexEnvi", {kGlTextureEnv, kGlTextureEnvMode, env});
                          cx.gl1("_glEnableClientState", {kGlVertexArray});
                          cx.gl1("_glEnableClientState", {kGlTexCoordArray});
                          cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                          cx.gl1("_glTexCoordPointer", {2, GL_FLOAT, 0, uv});
                          cx.gl1("_glColor4f",
                                 {f2u(0.5f), f2u(0.75f), f2u(1.0f), f2u(0.5f)});
                          cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      }});
    }

    cs.push_back({"ff-texture-matrix",
                  "GL_SHORT coordinates scaled by a texture matrix, which is how "
                  "a guest can say they are fractions",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      GLuint t = checkerTexture();
                      glActiveTexture(GL_TEXTURE0);
                      glBindTexture(GL_TEXTURE_2D, t);
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      const int16_t uv16[8] = {0, 0, 32767, 0, 0, 32767, 32767, 32767};
                      uint32_t uv = cx.put(uv16, sizeof uv16);
                      const float s = 1.0f / 32767.0f;
                      const float m[16] = {s, 0, 0, 0, 0, s, 0, 0,
                                           0, 0, 1, 0, 0, 0, 0, 1};
                      uint32_t mat = cx.put(m, sizeof m);
                      cx.gl1("_glMatrixMode", {kGlTextureMatrix});
                      cx.gl1("_glLoadMatrixf", {mat});
                      cx.gl1("_glMatrixMode", {kGlModelview});
                      cx.gl1("_glEnable", {kGlTexture2D});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glEnableClientState", {kGlTexCoordArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glTexCoordPointer", {2, GL_SHORT, 0, uv});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-alpha-test",
                  "glAlphaFunc(GL_GREATER, 0.5) over a texture with a graded alpha, "
                  "which is how a glyph is cut out of its quad",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      GLuint t = checkerTexture(true);
                      glActiveTexture(GL_TEXTURE0);
                      glBindTexture(GL_TEXTURE_2D, t);
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      uint32_t uv = ffQuadTexcoords(cx);
                      cx.gl1("_glEnable", {kGlTexture2D});
                      cx.gl1("_glEnable", {kGlAlphaTest});
                      cx.gl1("_glAlphaFunc", {kGlGreater, f2u(0.5f)});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glEnableClientState", {kGlTexCoordArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glTexCoordPointer", {2, GL_FLOAT, 0, uv});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-clip-plane",
                  "two clip planes set under an identity modelview",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      // x >= 24 and y <= 40, in the ortho space above.
                      uint32_t p0 = cx.putf({1, 0, 0, -24});
                      uint32_t p1 = cx.putf({0, -1, 0, 40});
                      cx.gl1("_glClipPlanef", {kGlClipPlane0 + 0, p0});
                      cx.gl1("_glClipPlanef", {kGlClipPlane0 + 1, p1});
                      cx.gl1("_glEnable", {kGlClipPlane0 + 0});
                      cx.gl1("_glEnable", {kGlClipPlane0 + 1});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-clip-plane-under-modelview",
                  "the same two planes set under a translated modelview, which is "
                  "where the inverse-transpose has to be right",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = ffQuadPositions(cx, -24, -24, 24, 24);
                      cx.gl1("_glTranslatef", {f2u(32.0f), f2u(32.0f), f2u(0.0f)});
                      cx.gl1("_glScalef", {f2u(1.0f), f2u(0.5f), f2u(1.0f)});
                      // In *object* coordinates now, which is what glClipPlane
                      // takes: the shim transforms them by the inverse-transpose
                      // of the modelview standing at the call.
                      uint32_t p0 = cx.putf({1, 0, 0, 8});
                      uint32_t p1 = cx.putf({0, -1, 0, 8});
                      cx.gl1("_glClipPlanef", {kGlClipPlane0 + 0, p0});
                      cx.gl1("_glClipPlanef", {kGlClipPlane0 + 1, p1});
                      cx.gl1("_glEnable", {kGlClipPlane0 + 0});
                      cx.gl1("_glEnable", {kGlClipPlane0 + 1});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f", {f2u(0.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    // Fog: the three modes, the off case and the alpha case.
    //
    // The quad is pushed back along z so that there is a fog coordinate at all.
    // Under an identity modelview a two-component vertex array puts every
    // vertex at eye z = 0, which is where every mode's factor is exactly one
    // and no blend happens -- a fog test drawn there would pass against a
    // shader that had no fog in it.
    struct FogCase {
        const char* name;
        const char* what;
        GLenum mode;
        float density, start, end, z;
    };
    // GL_LINEAR at half the range, and the two exponentials at a density and
    // distance whose factor is a number that is not near either end: e^-1 and
    // e^-0.25, which are 0.368 and 0.779. A factor of nearly one or nearly
    // zero would agree between a right blend and a missing one.
    static const FogCase fogs[] = {
        {"ff-fog-linear", "GL_LINEAR fog, halfway between start and end",
         kGlLinear, 1.0f, 0.0f, 1.0f, 0.5f},
        {"ff-fog-exp", "GL_EXP fog at density 2 and distance 0.5", kGlExp, 2.0f,
         0.0f, 1.0f, 0.5f},
        {"ff-fog-exp2", "GL_EXP2 fog at density 1 and distance 0.5", kGlExp2,
         1.0f, 0.0f, 1.0f, 0.5f},
    };
    for (const FogCase& fc : fogs) {
        cs.push_back({fc.name, fc.what, [fc](Ctx& cx) {
                          ffBegin(cx);
                          uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                          uint32_t col = cx.putf({0.2f, 0.4f, 0.9f, 1.0f});
                          cx.gl1("_glTranslatef",
                                 {f2u(0.0f), f2u(0.0f), f2u(-fc.z)});
                          cx.gl1("_glFogf", {kGlFogMode, f2u((float)fc.mode)});
                          cx.gl1("_glFogf", {kGlFogDensity, f2u(fc.density)});
                          cx.gl1("_glFogf", {kGlFogStart, f2u(fc.start)});
                          cx.gl1("_glFogf", {kGlFogEnd, f2u(fc.end)});
                          cx.gl1("_glFogfv", {kGlFogColor, col});
                          cx.gl1("_glEnable", {kGlFog});
                          cx.gl1("_glEnableClientState", {kGlVertexArray});
                          cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                          cx.gl1("_glColor4f", {f2u(1.0f), f2u(0.9f), f2u(0.1f),
                                                f2u(1.0f)});
                          cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      }});
    }

    // Lines: the three kinds, flat colour, with fog and without. Nothing else in
    // here draws one, and a guest can draw its rails and grid as nothing but
    // lines -- under fog, in perspective. The diagonal and the two axis-aligned
    // segments keep a line from hiding along a pixel edge.
    struct LineCase {
        const char* name;
        const char* what;
        GLenum mode;
        int count;
        bool fog;
    };
    static const LineCase lines[] = {
        {"ff-lines", "GL_LINES, three segments, flat colour", GL_LINES, 6, false},
        {"ff-lines-fog", "GL_LINES under GL_EXP2 fog", GL_LINES, 6, true},
        {"ff-line-strip", "GL_LINE_STRIP through four points", GL_LINE_STRIP, 4, false},
        {"ff-line-loop", "GL_LINE_LOOP through four points, closed", GL_LINE_LOOP, 4, false},
    };
    for (const LineCase& lc : lines) {
        cs.push_back({lc.name, lc.what, [lc](Ctx& cx) {
                          ffBegin(cx);
                          const uint32_t pos = lc.count == 6
                              ? cx.putf({8, 8, 56, 56, 8, 32, 56, 32, 32, 8, 32, 56})
                              : cx.putf({10, 10, 54, 10, 54, 54, 10, 54});
                          if (lc.fog) {
                              const uint32_t col = cx.putf({0.0f, 0.0f, 0.0f, 1.0f});
                              cx.gl1("_glTranslatef", {f2u(0.0f), f2u(0.0f), f2u(-0.5f)});
                              cx.gl1("_glFogf", {kGlFogMode, f2u((float)kGlExp2)});
                              cx.gl1("_glFogf", {kGlFogDensity, f2u(1.0f)});
                              cx.gl1("_glFogfv", {kGlFogColor, col});
                              cx.gl1("_glEnable", {kGlFog});
                          }
                          cx.gl1("_glEnableClientState", {kGlVertexArray});
                          cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                          cx.gl1("_glColor4f", {f2u(1.0f), f2u(0.9f), f2u(0.1f), f2u(1.0f)});
                          cx.gl1("_glDrawArrays", {lc.mode, 0, (uint32_t)lc.count});
                      }});
    }

    // And lines the way a guest's rails are drawn: three-component vertices out
    // of a buffer object, in perspective, depth-tested, blended and fogged.
    // Each condition is a case of its own on top of the one before, so the
    // first that disagrees names the condition.
    struct RailCase {
        const char* name;
        const char* what;
        bool vbo, persp, depth, fog;
    };
    static const RailCase rails[] = {
        {"ff-rails-vbo", "GL_LINES from a buffer object", true, false, false, false},
        {"ff-rails-persp", "...in perspective", true, true, false, false},
        {"ff-rails-depth", "...depth-tested", true, true, true, false},
        {"ff-rails-fog", "...and fogged, GL_EXP2 at density 0.015", true, true, true, true},
    };
    for (const RailCase& rc : rails) {
        cs.push_back({rc.name, rc.what, [rc](Ctx& cx) {
                          ffBegin(cx);
                          // Ortho units, or a frustum whose near plane is the
                          // 64-unit target at z = -1 and the rails 30 units in.
                          std::vector<float> v = {8, 8, 0, 56, 56, 0, 8, 32, 0,
                                                  56, 32, 0, 32, 8, 0, 32, 56, 0};
                          if (rc.persp) {
                              cx.gl1("_glMatrixMode", {kGlProjection});
                              cx.gl1("_glLoadIdentity", {});
                              cx.gl1("_glFrustumf", {f2u(-1.0f), f2u(1.0f), f2u(-1.0f), f2u(1.0f),
                                                     f2u(1.0f), f2u(100.0f)});
                              cx.gl1("_glMatrixMode", {kGlModelview});
                              cx.gl1("_glLoadIdentity", {});
                              for (size_t i = 0; i < v.size(); i += 3) {
                                  v[i] = (v[i] - 32.0f) / 32.0f * 30.0f;
                                  v[i + 1] = (v[i + 1] - 32.0f) / 32.0f * 30.0f;
                                  v[i + 2] = -30.0f;
                              }
                          }
                          if (rc.depth) {
                              cx.gl1("_glEnable", {GL_DEPTH_TEST});
                              cx.gl1("_glDepthFunc", {GL_LEQUAL});
                          }
                          cx.gl1("_glEnable", {GL_BLEND});
                          cx.gl1("_glBlendFunc", {GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA});
                          if (rc.fog) {
                              const uint32_t col = cx.putf({0.0f, 0.0f, 0.0f, 1.0f});
                              cx.gl1("_glFogf", {kGlFogMode, f2u((float)kGlExp2)});
                              cx.gl1("_glFogf", {kGlFogDensity, f2u(0.015f)});
                              cx.gl1("_glFogfv", {kGlFogColor, col});
                              cx.gl1("_glEnable", {kGlFog});
                          }
                          const uint32_t data = cx.put(v.data(), v.size() * sizeof(float));
                          const uint32_t name = cx.put(nullptr, 4);
                          cx.gl1("_glGenBuffers", {1, name});
                          cx.gl1("_glBindBuffer", {GL_ARRAY_BUFFER, cx.memory->read<uint32_t>(name)});
                          cx.gl1("_glBufferData", {GL_ARRAY_BUFFER,
                                                   (uint32_t)(v.size() * sizeof(float)), data,
                                                   GL_STATIC_DRAW});
                          cx.gl1("_glEnableClientState", {kGlVertexArray});
                          cx.gl1("_glVertexPointer", {3, GL_FLOAT, 0, 0});
                          cx.gl1("_glColor4f", {f2u(0.69f), f2u(0.27f), f2u(0.52f), f2u(1.0f)});
                          cx.gl1("_glDrawArrays", {GL_LINES, 0, 6});
                          cx.gl1("_glBindBuffer", {GL_ARRAY_BUFFER, 0});
                          cx.gl1("_glDisable", {GL_DEPTH_TEST});
                          cx.gl1("_glDisable", {kGlFog});
                          cx.gl1("_glDisable", {GL_BLEND});
                      }});
    }

    // A draw with the depth test off writes no depth, whatever glDepthMask
    // says. The first quad is near (depth 0.05) with the test disabled and the
    // mask on; the second is behind it (0.5) under GL_LEQUAL. GL never wrote
    // the first one's depth, so the second is drawn over it.
    cs.push_back({"ff-depth-off-writes-nothing",
                  "a draw with GL_DEPTH_TEST off leaves the depth buffer alone",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      const uint32_t nearq = cx.putf({8, 8, 0.9f, 56, 8, 0.9f, 8, 56, 0.9f,
                                                      56, 56, 0.9f});
                      const uint32_t farq = cx.putf({16, 16, 0, 48, 16, 0, 16, 48, 0,
                                                     48, 48, 0});
                      cx.gl1("_glDepthMask", {1});
                      cx.gl1("_glDisable", {GL_DEPTH_TEST});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {3, GL_FLOAT, 0, nearq});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      cx.gl1("_glEnable", {GL_DEPTH_TEST});
                      cx.gl1("_glDepthFunc", {GL_LEQUAL});
                      cx.gl1("_glVertexPointer", {3, GL_FLOAT, 0, farq});
                      cx.gl1("_glColor4f", {f2u(0.0f), f2u(1.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      cx.gl1("_glDisable", {GL_DEPTH_TEST});
                  }});

    // The same parameters with the switch never thrown. What this pins is that
    // the fog variant is chosen by the switch and not by having been told a
    // colour: a shim that fogged whenever fog was configured would draw this
    // one blended, and a guest that sets its fog up at start-up and turns it on
    // for one screen is the ordinary case.
    cs.push_back({"ff-fog-off",
                  "fog fully parameterised and never enabled",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      uint32_t col = cx.putf({0.2f, 0.4f, 0.9f, 1.0f});
                      cx.gl1("_glTranslatef", {f2u(0.0f), f2u(0.0f), f2u(-0.5f)});
                      cx.gl1("_glFogf", {kGlFogMode, f2u((float)kGlLinear)});
                      cx.gl1("_glFogf", {kGlFogStart, f2u(0.0f)});
                      cx.gl1("_glFogf", {kGlFogEnd, f2u(1.0f)});
                      cx.gl1("_glFogfv", {kGlFogColor, col});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f",
                             {f2u(1.0f), f2u(0.9f), f2u(0.1f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    // Fog blends three channels and leaves alpha alone, which is the one part
    // of the rule that is easy to get wrong and invisible against an opaque
    // clear. Drawn with blending on over a red background: an alpha the fog
    // had touched would change how much of the background shows through.
    cs.push_back({"ff-fog-keeps-alpha",
                  "fog under GL_BLEND, where a changed alpha would show",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      cx.gl1("_glClearColor",
                             {f2u(1.0f), f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glClear", {(uint32_t)GL_COLOR_BUFFER_BIT});
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      uint32_t col = cx.putf({0.0f, 0.0f, 1.0f, 1.0f});
                      cx.gl1("_glTranslatef", {f2u(0.0f), f2u(0.0f), f2u(-0.5f)});
                      cx.gl1("_glFogf", {kGlFogMode, f2u((float)kGlLinear)});
                      cx.gl1("_glFogf", {kGlFogStart, f2u(0.0f)});
                      cx.gl1("_glFogf", {kGlFogEnd, f2u(1.0f)});
                      cx.gl1("_glFogfv", {kGlFogColor, col});
                      cx.gl1("_glEnable", {kGlFog});
                      cx.gl1("_glEnable", {(uint32_t)GL_BLEND});
                      cx.gl1("_glBlendFunc",
                             {GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f",
                             {f2u(0.0f), f2u(1.0f), f2u(0.0f), f2u(0.5f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    // Lighting. Every case sets a material that is not the default, so a shim
    // that lit with GL's own table instead of the guest's would draw a
    // different colour; and every one puts the geometry where a normal
    // matters, which the flat z = 0 quad of the other cases does not.
    //
    // A helper because eight cases share the frame: the quad, the material and
    // the one light. What each case then changes is the one thing it is about.
    auto litQuad = [](Ctx& cx) -> uint32_t {
        uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
        cx.gl1("_glMaterialfv", {kGlFrontAndBack, kGlAmbient,
                                 cx.putf({0.1f, 0.1f, 0.1f, 1.0f})});
        cx.gl1("_glMaterialfv", {kGlFrontAndBack, kGlDiffuse,
                                 cx.putf({0.8f, 0.4f, 0.2f, 1.0f})});
        cx.gl1("_glLightModelfv",
               {kGlLightModelAmbient, cx.putf({0.3f, 0.3f, 0.3f, 1.0f})});
        cx.gl1("_glEnableClientState", {kGlVertexArray});
        cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
        return pos;
    };

    cs.push_back({"ff-light-diffuse",
                  "one directional light, the normal straight at it",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      cx.gl1("_glLightfv", {kGlLight0, kGlDiffuse,
                                            cx.putf({1.0f, 1.0f, 0.8f, 1.0f})});
                      cx.gl1("_glLightfv", {kGlLight0, kGlPosition,
                                            cx.putf({0.0f, 0.0f, 1.0f, 0.0f})});
                      cx.gl1("_glNormal3f",
                             {f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glEnable", {kGlLighting});
                      cx.gl1("_glEnable", {kGlLight0});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-light-normal-away",
                  "the same light with the normal turned away, which must leave "
                  "only the ambient terms",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      cx.gl1("_glLightfv", {kGlLight0, kGlDiffuse,
                                            cx.putf({1.0f, 1.0f, 0.8f, 1.0f})});
                      cx.gl1("_glLightfv", {kGlLight0, kGlPosition,
                                            cx.putf({0.0f, 0.0f, 1.0f, 0.0f})});
                      cx.gl1("_glNormal3f",
                             {f2u(0.0f), f2u(0.0f), f2u(-1.0f)});
                      cx.gl1("_glEnable", {kGlLighting});
                      cx.gl1("_glEnable", {kGlLight0});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-light-specular",
                  "a specular highlight, which is the only term that reads the "
                  "shininess and the half vector",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      cx.gl1("_glMaterialfv", {kGlFrontAndBack, kGlSpecular,
                                               cx.putf({1.0f, 1.0f, 1.0f, 1.0f})});
                      cx.gl1("_glMaterialf",
                             {kGlFrontAndBack, kGlShininess, f2u(8.0f)});
                      cx.gl1("_glLightfv", {kGlLight0, kGlSpecular,
                                            cx.putf({1.0f, 1.0f, 1.0f, 1.0f})});
                      cx.gl1("_glLightfv", {kGlLight0, kGlPosition,
                                            cx.putf({0.0f, 0.0f, 1.0f, 0.0f})});
                      cx.gl1("_glNormal3f",
                             {f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glEnable", {kGlLighting});
                      cx.gl1("_glEnable", {kGlLight0});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-light-emission",
                  "an emissive material, which is added before any light is",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      cx.gl1("_glMaterialfv", {kGlFrontAndBack, kGlEmission,
                                               cx.putf({0.0f, 0.3f, 0.5f, 1.0f})});
                      cx.gl1("_glEnable", {kGlLighting});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-light-normal-array",
                  "GL_NORMAL_ARRAY: a different normal at each corner, so the "
                  "quad has a gradient across it",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      uint32_t nrm = cx.putf({0, 0, 1, 1, 0, 0, -1, 0, 0, 0, 1, 0});
                      cx.gl1("_glEnableClientState", {kGlNormalArray});
                      cx.gl1("_glNormalPointer", {GL_FLOAT, 0, nrm});
                      cx.gl1("_glLightfv", {kGlLight0, kGlDiffuse,
                                            cx.putf({1.0f, 1.0f, 1.0f, 1.0f})});
                      cx.gl1("_glLightfv", {kGlLight0, kGlPosition,
                                            cx.putf({0.0f, 0.0f, 1.0f, 0.0f})});
                      cx.gl1("_glEnable", {kGlLighting});
                      cx.gl1("_glEnable", {kGlLight0});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-light-colour-material",
                  "GL_COLOR_MATERIAL, where the ambient and diffuse material "
                  "come from the vertex colour instead of glMaterial",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      uint32_t col = cx.putf({1, 0, 0, 1, 0, 1, 0, 1,
                                              0, 0, 1, 1, 1, 1, 0, 1});
                      cx.gl1("_glEnableClientState", {kGlColorArray});
                      cx.gl1("_glColorPointer", {4, GL_FLOAT, 0, col});
                      cx.gl1("_glLightfv", {kGlLight0, kGlDiffuse,
                                            cx.putf({1.0f, 1.0f, 1.0f, 1.0f})});
                      cx.gl1("_glLightfv", {kGlLight0, kGlPosition,
                                            cx.putf({0.0f, 0.0f, 1.0f, 0.0f})});
                      cx.gl1("_glNormal3f", {f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glEnable", {kGlColorMaterial});
                      cx.gl1("_glEnable", {kGlLighting});
                      cx.gl1("_glEnable", {kGlLight0});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-light-attenuated",
                  "a positional light with quadratic attenuation, close enough "
                  "to the quad that the falloff is across it",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      cx.gl1("_glLightfv", {kGlLight0, kGlDiffuse,
                                            cx.putf({1.0f, 1.0f, 1.0f, 1.0f})});
                      // w = 1: a place, not a direction, and one right above
                      // the middle of the quad.
                      cx.gl1("_glLightfv", {kGlLight0, kGlPosition,
                                            cx.putf({32.0f, 32.0f, 20.0f, 1.0f})});
                      cx.gl1("_glLightf",
                             {kGlLight0, kGlQuadraticAtten, f2u(0.002f)});
                      cx.gl1("_glNormal3f", {f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glEnable", {kGlLighting});
                      cx.gl1("_glEnable", {kGlLight0});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-light-spot",
                  "a spot cone narrow enough to fall inside the quad",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      cx.gl1("_glLightfv", {kGlLight0, kGlDiffuse,
                                            cx.putf({1.0f, 1.0f, 1.0f, 1.0f})});
                      cx.gl1("_glLightfv", {kGlLight0, kGlPosition,
                                            cx.putf({32.0f, 32.0f, 30.0f, 1.0f})});
                      cx.gl1("_glLightfv", {kGlLight0, kGlSpotDirection,
                                            cx.putf({0.0f, 0.0f, -1.0f, 0.0f})});
                      cx.gl1("_glLightf", {kGlLight0, kGlSpotCutoff, f2u(20.0f)});
                      cx.gl1("_glLightf", {kGlLight0, kGlSpotExponent, f2u(4.0f)});
                      cx.gl1("_glNormal3f", {f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glEnable", {kGlLighting});
                      cx.gl1("_glEnable", {kGlLight0});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    // Everything set and the master switch never thrown, for the reason
    // ff-fog-off exists: a shim that lit whenever a light was *configured*
    // would draw this one lit, and a guest that sets its lights up at start-up
    // and turns lighting on for one screen is the ordinary case.
    cs.push_back({"ff-light-off",
                  "lights and material fully set, GL_LIGHTING never enabled",
                  [litQuad](Ctx& cx) {
                      ffBegin(cx);
                      litQuad(cx);
                      cx.gl1("_glLightfv", {kGlLight0, kGlDiffuse,
                                            cx.putf({1.0f, 1.0f, 1.0f, 1.0f})});
                      cx.gl1("_glLightfv", {kGlLight0, kGlPosition,
                                            cx.putf({0.0f, 0.0f, 1.0f, 0.0f})});
                      cx.gl1("_glNormal3f", {f2u(0.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glEnable", {kGlLight0});
                      cx.gl1("_glColor4f",
                             {f2u(0.9f), f2u(0.2f), f2u(0.4f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-matrix-palette",
                  "GL_MATRIX_PALETTE_OES: two bones, half a vertex each, which is "
                  "what a skinned figure of the era is",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      const float ident[16] = {1, 0, 0, 0, 0, 1, 0, 0,
                                               0, 0, 1, 0, 0, 0, 0, 1};
                      const float shifted[16] = {1, 0, 0, 0, 0, 1, 0, 0,
                                                 0, 0, 1, 0, 24, 8, 0, 1};
                      uint32_t m0 = cx.put(ident, sizeof ident);
                      uint32_t m1 = cx.put(shifted, sizeof shifted);
                      cx.gl1("_glEnable", {kGlMatrixPalette});
                      cx.gl1("_glMatrixMode", {kGlMatrixPalette});
                      cx.gl1("_glCurrentPaletteMatrixOES", {0});
                      cx.gl1("_glLoadMatrixf", {m0});
                      cx.gl1("_glCurrentPaletteMatrixOES", {1});
                      cx.gl1("_glLoadMatrixf", {m1});
                      cx.gl1("_glMatrixMode", {kGlModelview});
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 32, 32);
                      // The shader reads three units, so both arrays are three
                      // wide; the third weight is zero and drops out.
                      const uint8_t ix[4][3] = {{0, 1, 0}, {0, 1, 0}, {0, 1, 0}, {0, 1, 0}};
                      uint32_t index = cx.put(ix, sizeof ix);
                      uint32_t weight = cx.putf({0.5f, 0.5f, 0, 0.5f, 0.5f, 0,
                                                 0.5f, 0.5f, 0, 0.5f, 0.5f, 0});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glEnableClientState", {kGlMatrixIndexArray});
                      cx.gl1("_glEnableClientState", {kGlWeightArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glMatrixIndexPointerOES",
                             {3, GL_UNSIGNED_BYTE, 0, index});
                      cx.gl1("_glWeightPointerOES", {3, GL_FLOAT, 0, weight});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(0.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-texture-incomplete",
                  "an ES 1.1 draw naming a texture with no image; ES 1.1 switches "
                  "texturing off where ES 2.0 samples opaque black",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      GLuint t = 0;
                      glGenTextures(1, &t);
                      glActiveTexture(GL_TEXTURE0);
                      glBindTexture(GL_TEXTURE_2D, t);  // no glTexImage2D
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      uint32_t uv = ffQuadTexcoords(cx);
                      cx.gl1("_glEnable", {kGlTexture2D});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glEnableClientState", {kGlTexCoordArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glTexCoordPointer", {2, GL_FLOAT, 0, uv});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(0.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    // Unit 0 textured and drawn with unit 1 selected, as an engine that keeps
    // its units as a stack leaves it (the unit above the texture it pushed).
    // The draw samples unit 0 whatever glActiveTexture last said, so the
    // checker's four colours are on the quad. Both arms go through the same
    // shim, so a shim that asks the active unit draws the same white square in
    // both and agrees with itself -- the four quadrants are therefore read back
    // and must differ.
    cs.push_back({"ff-texture-other-unit-active",
                  "an ES 1.1 draw textured on unit 0 with unit 1 the active unit",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      GLuint t = checkerTexture();
                      cx.gl1("_glActiveTexture", {GL_TEXTURE0});
                      glBindTexture(GL_TEXTURE_2D, t);
                      cx.gl1("_glEnable", {kGlTexture2D});
                      cx.gl1("_glActiveTexture", {GL_TEXTURE1});
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      uint32_t uv = ffQuadTexcoords(cx);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glEnableClientState", {kGlTexCoordArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glTexCoordPointer", {2, GL_FLOAT, 0, uv});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      cx.gl1("_glActiveTexture", {GL_TEXTURE0});
                      std::vector<uint8_t> px(size_t(kW) * kH * 4);
                      glReadPixels(0, 0, kW, kH, GL_RGBA, GL_UNSIGNED_BYTE, px.data());
                      std::set<uint32_t> seen;
                      for (int y : {20, 44})
                          for (int x : {20, 44}) {
                              uint32_t c;
                              memcpy(&c, &px[(size_t(y) * kW + x) * 4], 4);
                              seen.insert(c);
                          }
                      if (seen.size() != 4)
                          cx.refuse("the quad's four quadrants are " +
                                    std::to_string(seen.size()) +
                                    " colour(s): unit 0's texture was not sampled");
                  }});

    // cocos2d's CCParticleSystemPoint, reduced to one particle: GL_POINTS with
    // a size from GL_POINT_SIZE_ARRAY_OES, GL_POINT_SPRITE_OES on, unit zero's
    // coordinate replaced, and the texture coordinate array switched off. The
    // 2x2 checker then lies across the point a texel to a quadrant. Read back
    // as well as compared: both arms run the same shim, and a shim that
    // dropped the sprite or the size draws the same wrong picture in both --
    // an untextured dot, or nothing at all.
    cs.push_back({"ff-point-sprite",
                  "an ES 1.1 point sprite sized by the point size array, as "
                  "cocos2d draws a particle",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      GLuint t = checkerTexture();
                      cx.gl1("_glActiveTexture", {GL_TEXTURE0});
                      glBindTexture(GL_TEXTURE_2D, t);
                      cx.gl1("_glEnable", {kGlTexture2D});
                      cx.gl1("_glEnable", {kGlPointSpriteOES});
                      cx.gl1("_glTexEnvi", {kGlPointSpriteOES, kGlCoordReplaceOES, 1});
                      uint32_t pos = cx.putf({32.0f, 32.0f});
                      uint32_t size = cx.putf({32.0f});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glDisableClientState", {kGlTexCoordArray});
                      cx.gl1("_glEnableClientState", {kGlPointSizeArrayOES});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glPointSizePointerOES", {GL_FLOAT, 0, size});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_POINTS, 0, 1});
                      cx.gl1("_glDisableClientState", {kGlPointSizeArrayOES});
                      cx.gl1("_glDisable", {kGlPointSpriteOES});
                      std::vector<uint8_t> px(size_t(kW) * kH * 4);
                      glReadPixels(0, 0, kW, kH, GL_RGBA, GL_UNSIGNED_BYTE, px.data());
                      std::set<uint32_t> seen;
                      for (int y : {24, 40})
                          for (int x : {24, 40}) {
                              uint32_t c;
                              memcpy(&c, &px[(size_t(y) * kW + x) * 4], 4);
                              seen.insert(c);
                          }
                      if (seen.size() != 4)
                          cx.refuse("the point's four quadrants are " +
                                    std::to_string(seen.size()) +
                                    " colour(s): the sprite was not textured across, or "
                                    "not drawn at its size");
                  }});

    cs.push_back({"ff-blend-over-clear",
                  "the ES 1.1 blend a guest can draw every sprite with",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      cx.gl1("_glClearColor",
                             {f2u(0.0f), f2u(0.0f), f2u(0.4f), f2u(1.0f)});
                      cx.gl1("_glClear", {GL_COLOR_BUFFER_BIT});
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      cx.gl1("_glEnable", {GL_BLEND});
                      cx.gl1("_glBlendFunc", {GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA});
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f",
                             {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(0.25f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});

    cs.push_back({"ff-drawelements-short",
                  "an ES 1.1 indexed draw, the shape a mesh of this era arrives in",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      uint32_t pos = cx.putf({8, 8, 56, 8, 8, 56, 56, 56});
                      const uint16_t ix[6] = {0, 1, 2, 1, 3, 2};
                      uint32_t index = cx.put(ix, sizeof ix);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f", {f2u(0.2f), f2u(0.9f), f2u(0.4f), f2u(1.0f)});
                      cx.gl1("_glDrawElements",
                             {GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, index});
                  }});

    // The same through the ES 1.1 shim, which decides for itself whether a
    // draw is textured: unit zero with nothing bound has the default texture
    // behind it, and that texture has an image once the guest gives it one.
    cs.push_back({"ff-default-texture",
                  "an ES 1.1 draw textured with texture name zero",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      const uint8_t texels[16] = {255, 0,   0,   255,
                                                  0,   255, 0,   255,
                                                  0,   0,   255, 255,
                                                  255, 255, 0,   255};
                      cx.gl1("_glActiveTexture", {GL_TEXTURE0});
                      glBindTexture(GL_TEXTURE_2D, 0);
                      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA,
                                   GL_UNSIGNED_BYTE, texels);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                      cx.gl1("_glEnable", {kGlTexture2D});
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      uint32_t uv = ffQuadTexcoords(cx);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glEnableClientState", {kGlTexCoordArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glTexCoordPointer", {2, GL_FLOAT, 0, uv});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      std::vector<uint8_t> px(size_t(kW) * kH * 4);
                      glReadPixels(0, 0, kW, kH, GL_RGBA, GL_UNSIGNED_BYTE, px.data());
                      std::set<uint32_t> seen;
                      for (int y : {20, 44})
                          for (int x : {20, 44}) {
                              uint32_t c;
                              memcpy(&c, &px[(size_t(y) * kW + x) * 4], 4);
                              seen.insert(c);
                          }
                      if (seen.size() != 4)
                          cx.refuse("the quad's four quadrants are " +
                                    std::to_string(seen.size()) +
                                    " colour(s): texture zero was not sampled");
                  }});

    // An engine that saves the client selector and puts it back: it reads
    // GL_CLIENT_ACTIVE_TEXTURE, works, and hands what it read to
    // glClientActiveTexture. The answer has to be a unit's name -- a zero put
    // back selected no unit at all and every texture coordinate array set from
    // there on was dropped. And a selector that is no unit's name is
    // GL_INVALID_ENUM and leaves the selection alone. Both arms run the same
    // shim, so the answers are checked here and the quadrants read back.
    cs.push_back({"ff-client-active-texture-restored",
                  "GL_CLIENT_ACTIVE_TEXTURE read, restored, and a bad selector refused",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      constexpr GLenum kGlClientActiveTexture = 0x84E1;
                      GLuint t = checkerTexture();
                      cx.gl1("_glActiveTexture", {GL_TEXTURE0});
                      glBindTexture(GL_TEXTURE_2D, t);
                      cx.gl1("_glEnable", {kGlTexture2D});
                      const uint32_t none = 0;
                      uint32_t saved = cx.put(&none, sizeof none);
                      cx.gl1("_glGetIntegerv", {kGlClientActiveTexture, saved});
                      const uint32_t first = cx.memory->read<uint32_t>(saved);
                      if (first != GL_TEXTURE0) {
                          cx.refuse("GL_CLIENT_ACTIVE_TEXTURE answered " +
                                    std::to_string(first) + " before any selection");
                          return;
                      }
                      cx.gl1("_glClientActiveTexture", {GL_TEXTURE1});
                      cx.gl1("_glGetIntegerv", {kGlClientActiveTexture, saved});
                      if (cx.memory->read<uint32_t>(saved) != GL_TEXTURE1) {
                          cx.refuse("GL_CLIENT_ACTIVE_TEXTURE did not follow the selection");
                          return;
                      }
                      cx.gl1("_glClientActiveTexture", {first});
                      cx.gl1("_glGetError", {});
                      // Not a unit's name: refused, and unit zero stays selected.
                      cx.gl1("_glClientActiveTexture", {0});
                      cx.gl1("_glGetError", {});
                      if (cx.cpu.r[0] != GL_INVALID_ENUM) {
                          cx.refuse("glClientActiveTexture(0) raised " +
                                    std::to_string(cx.cpu.r[0]) + ", not GL_INVALID_ENUM");
                          return;
                      }
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      uint32_t uv = ffQuadTexcoords(cx);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glEnableClientState", {kGlTexCoordArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glTexCoordPointer", {2, GL_FLOAT, 0, uv});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      std::vector<uint8_t> px(size_t(kW) * kH * 4);
                      glReadPixels(0, 0, kW, kH, GL_RGBA, GL_UNSIGNED_BYTE, px.data());
                      std::set<uint32_t> seen;
                      for (int y : {20, 44})
                          for (int x : {20, 44}) {
                              uint32_t c;
                              memcpy(&c, &px[(size_t(y) * kW + x) * 4], 4);
                              seen.insert(c);
                          }
                      if (seen.size() != 4)
                          cx.refuse("the quad's four quadrants are " +
                                    std::to_string(seen.size()) +
                                    " colour(s): the texture coordinate array was dropped");
                  }});

    // An engine that saves the blend factors around a draw of its own: it
    // reads GL_BLEND_DST and GL_BLEND_SRC, ES 1.1's names for the one pair it
    // has, blends additively, and hands what it read back to glBlendFunc. ES
    // 2.0 dropped the two names, so the answers are the shim's to give: a pair
    // of zeroes put back is glBlendFunc(GL_ZERO, GL_ZERO), and the quad drawn
    // after it leaves the clear colour where it should have been.
    cs.push_back({"ff-blend-factors-read-back",
                  "GL_BLEND_SRC and GL_BLEND_DST read, changed and restored",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      constexpr GLenum kGlBlendDst = 0x0BE0, kGlBlendSrc = 0x0BE1;
                      cx.gl1("_glEnable", {GL_BLEND});
                      cx.gl1("_glBlendFunc", {GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA});
                      const uint32_t none[2] = {0xABABABAB, 0xABABABAB};
                      uint32_t saved = cx.put(none, sizeof none);
                      cx.gl1("_glGetIntegerv", {kGlBlendDst, saved});
                      cx.gl1("_glGetIntegerv", {kGlBlendSrc, saved + 4});
                      const uint32_t dst = cx.memory->read<uint32_t>(saved);
                      const uint32_t src = cx.memory->read<uint32_t>(saved + 4);
                      if (src != GL_SRC_ALPHA || dst != GL_ONE_MINUS_SRC_ALPHA) {
                          cx.refuse("GL_BLEND_SRC, GL_BLEND_DST answered " +
                                    std::to_string(src) + ", " + std::to_string(dst));
                          return;
                      }
                      cx.gl1("_glBlendFunc", {GL_SRC_ALPHA, GL_ONE});
                      cx.gl1("_glGetIntegerv", {kGlBlendDst, saved});
                      if (cx.memory->read<uint32_t>(saved) != GL_ONE) {
                          cx.refuse("GL_BLEND_DST did not follow glBlendFunc");
                          return;
                      }
                      cx.gl1("_glBlendFunc", {src, dst});
                      cx.gl1("_glGetError", {});
                      if (cx.cpu.r[0] != GL_NO_ERROR) {
                          cx.refuse("reading the blend factors left error " +
                                    std::to_string(cx.cpu.r[0]));
                          return;
                      }
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                      uint8_t px[4] = {0, 0, 0, 0};
                      glReadPixels(32, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
                      if (px[0] != 255 || px[1] != 255 || px[2] != 255)
                          cx.refuse("an opaque white quad drawn with the restored factors read " +
                                    std::to_string(px[0]) + "," + std::to_string(px[1]) + "," +
                                    std::to_string(px[2]));
                  }});

    // A texture loader that asks how large a texture may be with glGetFixedv,
    // and halves its picture while either side is larger than the answer. GL
    // converts: integer state asked for as floats is the integer, and as
    // fixed the integer in 16.16. A zero for a name the float getter does not
    // list halves every picture to nothing. GL_MAX_TEXTURE_SIZE is the
    // backend's to answer and GL_MAX_LIGHTS the shim's, ES 2.0 having dropped
    // it; each is asked three ways into words set to a mark, and the three
    // must be one number, more than nothing.
    cs.push_back({"ff-integer-state-as-float-and-fixed",
                  "GL_MAX_TEXTURE_SIZE and GL_MAX_LIGHTS through glGetIntegerv, "
                  "glGetFloatv and glGetFixedv: one number each, not zero",
                  [](Ctx& cx) {
                      ffBegin(cx);
                      constexpr GLenum kGlMaxLights = 0x0D31;
                      const uint32_t none[3] = {0xABABABAB, 0xABABABAB, 0xABABABAB};
                      uint32_t got = cx.put(none, sizeof none);
                      for (GLenum name : {GLenum(GL_MAX_TEXTURE_SIZE), kGlMaxLights}) {
                          memcpy(cx.memory->host(got), none, sizeof none);
                          cx.gl1("_glGetIntegerv", {name, got});
                          cx.gl1("_glGetFloatv", {name, got + 4});
                          cx.gl1("_glGetFixedv", {name, got + 8});
                          const int32_t whole = cx.memory->read<int32_t>(got);
                          const uint32_t bits = cx.memory->read<uint32_t>(got + 4);
                          float real;
                          memcpy(&real, &bits, 4);
                          const int32_t fixed = cx.memory->read<int32_t>(got + 8);
                          NSLog(@"ios32: gldiff: ff-integer-state-as-float-and-fixed (%s arm): "
                                @"%#x is %d, as a float %g, as fixed %#x",
                                cx.metal ? "metal" : "gl", name, whole, (double)real, fixed);
                          if (whole <= 0 || real != static_cast<float>(whole) ||
                              static_cast<int64_t>(fixed) != static_cast<int64_t>(whole) * 65536) {
                              char why[128];
                              snprintf(why, sizeof why,
                                       "%#x is %d through glGetIntegerv, %g through "
                                       "glGetFloatv and %#x through glGetFixedv",
                                       name, whole, (double)real, fixed);
                              cx.refuse(why);
                              return;
                          }
                      }
                      cx.gl1("_glGetError", {});
                      if (cx.cpu.r[0] != GL_NO_ERROR) {
                          cx.refuse("asking the limits left error " + std::to_string(cx.cpu.r[0]));
                          return;
                      }
                      uint32_t pos = ffQuadPositions(cx, 8, 8, 56, 56);
                      cx.gl1("_glEnableClientState", {kGlVertexArray});
                      cx.gl1("_glVertexPointer", {2, GL_FLOAT, 0, pos});
                      cx.gl1("_glColor4f", {f2u(1.0f), f2u(1.0f), f2u(1.0f), f2u(1.0f)});
                      cx.gl1("_glDrawArrays", {GL_TRIANGLE_STRIP, 0, 4});
                  }});
