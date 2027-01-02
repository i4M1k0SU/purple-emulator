// Part of core/host/m32run.cpp: main's probe --ffshader.
        if (do_ffshader) {
            hdr("the texture environment, by what the texture is made of");
            // ES 1.1 combines a texture with the colour before it by the
            // components the texture's base format has (table 3.15): a
            // GL_ALPHA texture has no colour and a GL_RGB or GL_LUMINANCE one
            // no alpha. The fixed-function fragment shader is generated as
            // text by ffFragmentSource and told the kind of each unit's
            // texture in u_tex_base, as ffTextureBaseClass numbers it. The
            // text for one unit and for two is handed here, with its vertex
            // shader, to the translator the Metal backend links programs
            // with: a shader that does not translate costs every textured
            // draw. What it draws is build/metal_gl_check state's to say.
            auto row = [](const char* what, int v) { printf("  %-52s %d\n", what, v); };
            row("GL_ALPHA is kind (1)", ffTextureBaseClass(0x1906));
            row("GL_RGB is kind (2)", ffTextureBaseClass(0x1907));
            row("GL_LUMINANCE is kind (3)", ffTextureBaseClass(0x1909));
            row("GL_RGBA is kind (0)", ffTextureBaseClass(0x1908));
            row("GL_LUMINANCE_ALPHA is kind (4)", ffTextureBaseClass(0x190A));
            auto count = [](const std::string& s, const std::string& what) {
                int n = 0;
                for (size_t at = s.find(what); at != std::string::npos; at = s.find(what, at + 1)) ++n;
                return n;
            };
            for (int units = 1; units <= 2; ++units) {
                const std::string fs =
                    ffFragmentSource(true, true, units, false, false, false, false, false, false);
                const std::string vs =
                    ffVertexSource(units, true, 0, false, false, false, false, false, false);
                printf("  -- %d unit%s\n", units, units == 1 ? "" : "s");
                row("the kinds are declared (1)", count(fs, "uniform int u_tex_base[2];\n"));
                const GlslProgram p = glslTranslate(vs, fs, {{"a_position", 0},
                                                             {"a_texcoord", 1},
                                                             {"a_color", 2},
                                                             {"a_texcoord1", 6}});
                row("the pair translates for Metal (1)", p.ok ? 1 : 0);
                if (!p.ok) printf("     %s\n", p.error.c_str());
                int declared = 0;
                for (const GlslUniform& u : p.uniforms)
                    if (u.name == "u_tex_base" && u.array_len == 2) ++declared;
                row("...with the kinds a uniform of two (1)", declared);
            }
            return 0;
        }
