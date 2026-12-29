// Part of core/src/bridge/gles_bridge.mm: GlesBridge::call()'s chain: ES 1.1's fixed function -- matrices, colours, client state, lights, texture environments, pointers -- and vertex array objects.
    case 112:
    if (sym == "_glRotatef") {
        ffBegin();
        float angle = a.f(), x = a.f(), y = a.f(), z = a.f();
        float len = sqrtf(x * x + y * y + z * z);
        // GL leaves the matrix alone rather than dividing by nothing.
        if (len == 0.0f) return true;
        x /= len;
        y /= len;
        z /= len;
        float c = cosf(angle * float(M_PI) / 180.0f);
        float s = sinf(angle * float(M_PI) / 180.0f), k = 1.0f - c;
        float m[16];
        matIdentity(m);
        m[0] = x * x * k + c;
        m[1] = y * x * k + z * s;
        m[2] = x * z * k - y * s;
        m[4] = x * y * k - z * s;
        m[5] = y * y * k + c;
        m[6] = y * z * k + x * s;
        m[8] = x * z * k + y * s;
        m[9] = y * z * k - x * s;
        m[10] = z * z * k + c;
        ffPostMultiply(m);
        return true;
    }
    case 113:
    if (sym == "_glColor4f" || sym == "_glColor4ub") {
        ffBegin();
        // The bytes arrive one to a register and the ABI says nothing about the
        // upper three, so only the low one is any of our business.
        for (int i = 0; i < 4; ++i)
            ff_.color[i] = sym == "_glColor4f" ? a.f() : (a.u() & 0xff) / 255.0f;
        // IOS32_FFWATCH: the colour, into the per-frame trail. If a flat draw
        // comes out black, the trail says whether the guest set that black just
        // before it or left a stale one behind.
        if (ffWatchOn()) {
            char cl[48];
            snprintf(cl, sizeof cl, "C%.2f,%.2f,%.2f", ff_.color[0],
                     ff_.color[1], ff_.color[2]);
            ffWatchAppend(cl);
        }
        // The current colour multiplies every textured fragment under
        // GL_MODULATE, which is GL's default and what an app of this era
        // leaves it at -- so a black current colour erases the picture and
        // reads exactly like a texture that never arrived. Traced with its
        // values, because that is the difference between "the guest asked for
        // black" and "this side read the wrong registers".
        if (trace())
            NSLog(@"ios32:    %s %.3f %.3f %.3f %.3f", sym.c_str() + 1,
                  ff_.color[0], ff_.color[1], ff_.color[2], ff_.color[3]);
        return true;
    }
    case 114:
    if (sym == "_glEnableClientState" || sym == "_glDisableClientState") {
        ffBegin();
        GLenum array = a.u();
        bool on = sym == "_glEnableClientState";
        int slot = array == kVertexArray        ? 0
                   : array == kTexCoordArray    ? (ff_.client_unit == 0   ? 1
                                                   : ff_.client_unit == 1 ? 6
                                                                          : -1)
                   : array == kColorArray       ? 2
                   : array == kMatrixIndexArray ? 3
                   : array == kWeightArray      ? 4
                   : array == kNormalArray      ? 5
                   : array == kPointSizeArrayOES ? 7
                                                : -1;
        // The point size array is slot seven: a point draw with it on reads
        // a_point_size, so each particle is drawn at its own size.
        if (slot < 0) return true;
        ff_.array_on[slot] = on;
        if (on) glEnableVertexAttribArray(slot);
        else glDisableVertexAttribArray(slot);
        if (ffWatchOn()) {
            char e[8];
            snprintf(e, sizeof e, "%c%d", on ? '+' : '-', slot);
            ffWatchAppend(e);
        }
        return true;
    }
    // Everything ES 1.1 could put between a vertex and its final colour that
    // these shaders have no term for. Lighting, fog and a material all feed a
    // stage that was fixed in hardware, and reproducing them means shader
    // variants beyond the four here with uniforms to keep fed. The texture
    // environment is the one that is not simply missing: the generated shaders
    // multiply the texel into the colour that reached it, which is GL_MODULATE
    // and is also the mode ES 1.1 starts in, so a guest asking for that already
    // has it and a guest asking for a combiner is asking for a variant that
    // does not exist. All of it is consumed rather than refused, because an app
    // that sets this state out of habit should still get its geometry drawn.
    // The one piece of the texture environment the sprite subset needs: which
    // of the four combining functions a textured draw runs. The rest of the
    // environment -- the constant colour, the combiners, the scale -- is still
    // consumed and ignored.
    // ES 1.1's user clip planes, which ES 2.0 dropped and the generator refuses
    // to bridge along with the rest of OpenGLES.
    //
    // The plane arrives in object coordinates and the specification transforms
    // it by the inverse-transpose of the modelview in effect at the call, so
    // that is done here, once, rather than per draw.
    //
    // It used to be done only for a modelview that is a translation and a
    // scale, which is what a guest clipping a text box to an axis-aligned
    // rectangle sets, and a rotated one was left untransformed with a line in
    // the log. A guest that draws a quad under a rotated modelview and
    // re-specifies the same four full-screen planes in that rotated space
    // before every draw is where that shows. Untransformed they stop being the
    // screen's edges and become four half-planes at the quad's own angle: at 45
    // degrees the top edge arrives as "y - x >= 596", which keeps a corner of
    // the screen and throws away the rest of the quad. A rotation of one degree
    // is nearly the identity, which is why the fault reads as pieces missing
    // from some sprites rather than as clipping.
    //
    // Only the linear part is inverted: the modelview is affine here, and for
    // affine M the plane's normal is A^-T n and its distance d - (A^-T n) . t,
    // which is the same arithmetic the scale-only case did with a diagonal A.
    case 115:
    if (sym == "_glClipPlanef" || sym == "_glClipPlanex") {
        const GLenum plane = a.u();
        const uint32_t addr = a.u();
        const int i = (int)plane - (int)kClipPlane0;
        if (i < 0 || i >= FixedFunction::kClipPlanes) return true;
        const float* eq = (const float*)ptr(addr);
        if (!eq) return true;
        // The fixed-point form's equation is four 16.16 words, not floats.
        float from_fixed[4];
        if (sym == "_glClipPlanex") {
            for (int k = 0; k < 4; ++k) from_fixed[k] = ((const int32_t*)eq)[k] / 65536.0f;
            eq = from_fixed;
        }
        const float* m = ff_.stack[0][ff_.top[0]];
        // Column-major: element (row r, column c) is m[4c + r], so the linear
        // part read row by row is this.
        const float a00 = m[0], a01 = m[4], a02 = m[8];
        const float a10 = m[1], a11 = m[5], a12 = m[9];
        const float a20 = m[2], a21 = m[6], a22 = m[10];
        const float tx = m[12], ty = m[13], tz = m[14];
        const float det = a00 * (a11 * a22 - a12 * a21) -
                          a01 * (a10 * a22 - a12 * a20) +
                          a02 * (a10 * a21 - a11 * a20);
        float out[4] = {eq[0], eq[1], eq[2], eq[3]};
        if (det != 0.0f) {
            // A^-1 by the adjugate, held row by row as inv[row][column].
            const float k = 1.0f / det;
            const float inv[3][3] = {
                {(a11 * a22 - a12 * a21) * k, (a02 * a21 - a01 * a22) * k,
                 (a01 * a12 - a02 * a11) * k},
                {(a12 * a20 - a10 * a22) * k, (a00 * a22 - a02 * a20) * k,
                 (a02 * a10 - a00 * a12) * k},
                {(a10 * a21 - a11 * a20) * k, (a01 * a20 - a00 * a21) * k,
                 (a00 * a11 - a01 * a10) * k}};
            // Transposed on the way out, which is the column index moving.
            for (int c = 0; c < 3; ++c)
                out[c] = inv[0][c] * eq[0] + inv[1][c] * eq[1] + inv[2][c] * eq[2];
            out[3] = eq[3] - (out[0] * tx + out[1] * ty + out[2] * tz);
        } else {
            // A modelview that collapses a dimension has no inverse and no
            // geometry either -- every vertex it transforms lands on a plane.
            // The plane goes up as it arrived rather than as a division by
            // zero.
            once("a clip plane was set under a singular modelview and is left "
                 "in object coordinates");
        }
        memcpy(ff_.clip_plane[i], out, sizeof out);
        // The box itself, which is the one thing a picture with a piece
        // missing cannot be asked. A guest's boxes are rectangles of the screen
        // -- the whole of it for most sprites, a strip of its own for a score's
        // digits -- and every one of them comes out of this with a normal along
        // an axis however the modelview under it is turned. A plane that lands
        // here pointing diagonally is this transform being wrong again rather
        // than the guest asking for a diagonal cut.
        if (trace())
            NSLog(@"ios32:    glClipPlane%d [%.3f %.3f %.3f %.3f] under mv rows "
                   "[%.3f %.3f %.3f | %.3f %.3f %.3f | %.3f %.3f %.3f] xlate "
                   "[%.3f %.3f %.3f] -> [%.4f %.4f %.4f %.4f]",
                  i, eq[0], eq[1], eq[2], eq[3], a00, a01, a02, a10, a11, a12, a20, a21,
                  a22, tx, ty, tz, out[0], out[1], out[2], out[3]);
        return true;
    }
    case 116:
    if (sym == "_glTexEnvf" || sym == "_glTexEnvi" || sym == "_glTexEnvx") {
        const GLenum target = a.u(), pname = a.u();
        // A quantity comes as the call spells it: a float, an integer or 16.16.
        // An enum comes as itself but through glTexEnvf, where GL_REPLACE is
        // 7681.0.
        const uint32_t word = a.u();
        float number = 0.0f;
        if (sym == "_glTexEnvf") memcpy(&number, &word, sizeof number);
        else number = static_cast<float>(static_cast<int32_t>(word)) / (sym == "_glTexEnvx" ? 65536.0f : 1.0f);
        const GLenum value = sym == "_glTexEnvf" ? static_cast<GLenum>(std::max(number, 0.0f)) : word;
        // IOS32_FFWATCH: every distinct environment parameter the guest sets.
        if (ffWatchOn()) {
            char t[80];
            snprintf(t, sizeof t, "texenv target %#x pname %#x value %#x", target,
                     pname, value);
            static std::unordered_set<std::string> seen;
            if (seen.insert(t).second) NSLog(@"ios32: ffwatch: %s", t);
        }
        // Said with its arguments, on the unit it was aimed at. "The model is
        // dark" and "multi-texture combiners are not implemented" are the same
        // sentence only if the combiner in question is one that brightens, and
        // the general trace prints the entry point's name and nothing else --
        // so which of the pipeline's dozen environment parameters a guest is
        // setting, and to what, had no line anywhere.
        if (trace())
            NSLog(@"ios32:    glTexEnv on unit %d: target %#06x pname %#06x "
                   "value %#06x (%g)", ff_.active_unit, target, pname, value, number);
        FixedFunction::TexUnit& unit = ff_.unit[ff_.active_unit];
        // What each parameter takes and nothing else, as the device was asked
        // (tools/devprobe/cases/fw_gles_state.h): a value refused leaves what
        // was there.
        const auto choose = [&](int& kept, std::initializer_list<GLenum> known) {
            if (std::find(known.begin(), known.end(), value) != known.end()) kept = static_cast<int>(value);
            else raise(GL_INVALID_ENUM);
            return true;
        };
        // GL_COORD_REPLACE_OES, which is set through the point sprite's enum
        // as the target and belongs to the active unit.
        if (target == kPointSpriteOES && pname == kCoordReplaceOES) {
            unit.coord_replace = value != 0;
            return true;
        }
        if (target == kFilterControl && pname == kLodBias) {
            unit.lod_bias = number;
            return true;
        }
        if (target != kTextureEnv) {
            raise(GL_INVALID_ENUM);
            return true;
        }
        // The combiner's own parameters: each of the four runs is three
        // consecutive enums, so the index is the distance from the first.
        const auto run = [&](GLenum first) { return pname >= first && pname <= first + 2; };
        if (run(kSrc0Rgb)) return choose(unit.src_rgb[pname - kSrc0Rgb], {0x1702, 0x8576, 0x8577, 0x8578});
        if (run(kSrc0Alpha)) return choose(unit.src_alpha[pname - kSrc0Alpha], {0x1702, 0x8576, 0x8577, 0x8578});
        if (run(kOperand0Rgb)) return choose(unit.op_rgb[pname - kOperand0Rgb], {0x0300, 0x0301, 0x0302, 0x0303});
        if (run(kOperand0Alpha)) return choose(unit.op_alpha[pname - kOperand0Alpha], {0x0302, 0x0303});
        switch (pname) {
            case kTextureEnvMode: {
                const auto mode = std::find(std::begin(kEnvModes), std::end(kEnvModes), value);
                if (mode != std::end(kEnvModes)) unit.env = static_cast<int>(mode - std::begin(kEnvModes));
                else raise(GL_INVALID_ENUM);
                return true;
            }
            case kCombineRgb:
                return choose(unit.combine_rgb,
                              {0x0104, 0x1E01, 0x2100, 0x84E7, 0x8574, 0x8575, 0x86AE, 0x86AF});
            case kCombineAlpha:
                return choose(unit.combine_alpha, {0x0104, 0x1E01, 0x2100, 0x84E7, 0x8574, 0x8575});
            case kRgbScale:
            case kAlphaScale:
                if (number == 1.0f || number == 2.0f || number == 4.0f)
                    (pname == kRgbScale ? unit.rgb_scale : unit.alpha_scale) = number;
                else raise(GL_INVALID_VALUE);
                return true;
            default:
                raise(GL_INVALID_ENUM);
                return true;
        }
    }
    // The alpha test's own two calls. Everything else in the list below is
    // still refused; this one came out of it because a guest uses it to cut a
    // shape out of the quad it drew, and a quad that keeps every texel is not
    // a slightly wrong picture -- it is the glyph's own background painted
    // over whatever it was meant to sit on. A sheet of white lettering whose
    // clear texels are also pure white is the case in full: ignore the test
    // with blending off and the whole sheet lands as a white rectangle, taking
    // the lettering on it with it.
    case 117:
    if (sym == "_glAlphaFunc" || sym == "_glAlphaFuncx") {
        ffBegin();
        const GLenum func = a.u();
        // The x form carries a 16.16 fixed-point reference, which is the only
        // difference between the two.
        const float ref = sym == "_glAlphaFunc"
                              ? a.f()
                              : static_cast<float>(static_cast<int32_t>(a.u())) / 65536.0f;
        if (func < GL_NEVER || func > GL_ALWAYS) {
            raise(GL_INVALID_ENUM);
            return true;
        }
        ff_.alpha_func = static_cast<int>(func);
        ff_.alpha_ref = std::min(std::max(ref, 0.0f), 1.0f);
        if (trace())
            NSLog(@"ios32:    glAlphaFunc 0x%04x ref %.3f", ff_.alpha_func, ff_.alpha_ref);
        return true;
    }
    // Fog, which six of the staged apps switch on and every one of them
    // parameterises -- counted out of their own code, not guessed:
    // GL_FOG_DENSITY is set sixteen times, GL_FOG_COLOR six, the mode six and
    // the two ends five each. See tools/gl_census.py --enums.
    //
    // The four spellings are one call along two axes: a value or a pointer to
    // some, and floats or 16.16 fixed point. Only the colour is ever a vector
    // and only the mode is ever an enum -- and the mode is the reason the
    // fixed-point forms need a case of their own, because GL_EXP rendered as
    // 16.16 would be 0x08000000 and is not what a guest passes. The spec says
    // as much: glFogx with GL_FOG_MODE takes the enum itself. The float forms
    // carry it as a float, the way glTexEnvf carries GL_REPLACE as 7681.0.
    case 118:
    if (sym == "_glFogf" || sym == "_glFogfv" || sym == "_glFogx" ||
        sym == "_glFogxv") {
        ffBegin();
        const bool fixed = sym == "_glFogx" || sym == "_glFogxv";
        const bool vector = sym == "_glFogfv" || sym == "_glFogxv";
        const GLenum pname = a.u();
        // Every value arrives as a 32-bit word whichever spelling was used;
        // what differs is only how it is read back out of one.
        uint32_t words[4] = {0, 0, 0, 0};
        int have = 0;
        if (vector) {
            const uint32_t ptr = a.u();
            // A guest that passes null keeps the fog it had, which is what
            // reading nothing should leave behind.
            if (!ptr) return true;
            const int want = pname == kFogColor ? 4 : 1;
            for (int i = 0; i < want; ++i) words[i] = memory.read<uint32_t>(ptr + 4 * i);
            have = want;
        } else {
            words[0] = a.u();
            have = 1;
        }
        auto number = [&](uint32_t bits) -> float {
            if (!fixed) {
                float v;
                memcpy(&v, &bits, 4);
                return v;
            }
            return static_cast<float>(static_cast<int32_t>(bits)) / 65536.0f;
        };
        const float v = number(words[0]);
        switch (pname) {
            case kFogColor:
                // The scalar spellings have no colour to give.
                if (have == 4)
                    for (int i = 0; i < 4; ++i)
                        ff_.fog_color[i] = std::min(std::max(number(words[i]), 0.0f), 1.0f);
                else raise(GL_INVALID_ENUM);
                break;
            case kFogMode: {
                const int mode = fixed ? static_cast<int>(words[0]) : static_cast<int>(v);
                if (mode == 0x0800 || mode == 0x0801 || mode == 0x2601) ff_.fog_mode = mode;
                else raise(GL_INVALID_ENUM);
                break;
            }
            case kFogDensity:
                if (v >= 0.0f) ff_.fog_density = v;
                else raise(GL_INVALID_VALUE);
                break;
            case kFogStart: ff_.fog_start = v; break;
            case kFogEnd: ff_.fog_end = v; break;
            default: raise(GL_INVALID_ENUM); break;
        }
        if (trace())
            NSLog(@"ios32:    glFog 0x%04x -> mode 0x%04x colour %.2f %.2f %.2f "
                  @"start %.2f end %.2f density %.3f",
                  pname, ff_.fog_mode, ff_.fog_color[0], ff_.fog_color[1],
                  ff_.fog_color[2], ff_.fog_start, ff_.fog_end, ff_.fog_density);
        return true;
    }
    // The lights, the material and the light model. Seven of the staged apps
    // enable GL_LIGHTING; eleven set a light's diffuse colour, nine a
    // material's ambient, and five each of the attenuation and spot terms --
    // counted out of their own code by tools/gl_census.py --enums, which is
    // also where the shape of what to implement came from.
    //
    // Like the fog calls, four spellings along two axes: a value or a pointer,
    // floats or 16.16 fixed point. Unlike them these take a target first --
    // which light, or which face -- so the parameter is the second argument.
    case 119:
    if (sym == "_glLightf" || sym == "_glLightfv" || sym == "_glLightx" ||
        sym == "_glLightxv" || sym == "_glMaterialf" || sym == "_glMaterialfv" ||
        sym == "_glMaterialx" || sym == "_glMaterialxv" ||
        sym == "_glLightModelf" || sym == "_glLightModelfv" ||
        sym == "_glLightModelx" || sym == "_glLightModelxv") {
        ffBegin();
        // The two axes, read off the suffix rather than inferred: the last
        // letter is 'v' for the pointer forms, and the letter before it -- or
        // the last one for a scalar -- is 'f' or 'x'.
        const char last = sym[sym.size() - 1];
        const bool vector = last == 'v';
        const bool fixed = (vector ? sym[sym.size() - 2] : last) == 'x';
        const bool is_model = sym.find("LightModel") != std::string::npos;
        const bool is_light = !is_model && sym.find("Light") != std::string::npos;
        // The light model has no target: its two parameters belong to the
        // scene. The other two name a light or a face first.
        const GLenum target = is_model ? 0 : a.u();
        const GLenum pname = a.u();
        auto number = [&](uint32_t bits) -> float {
            if (!fixed) {
                float v;
                memcpy(&v, &bits, 4);
                return v;
            }
            return static_cast<float>(static_cast<int32_t>(bits)) / 65536.0f;
        };
        float v[4] = {0, 0, 0, 0};
        if (vector) {
            const uint32_t base = a.u();
            if (!base) return true;
            for (int i = 0; i < 4; ++i) v[i] = number(memory.read<uint32_t>(base + 4 * i));
        } else {
            v[0] = number(a.u());
        }
        if (is_model) {
            // GL_LIGHT_MODEL_TWO_SIDE is kept to be read back and not drawn by:
            // a back face is lit as the front is.
            if (pname == kLightModelTwoSide) {
                ff_.light_two_side = v[0] != 0.0f;
                if (ff_.light_two_side) once("two-sided lighting is kept but not applied: a face "
                                             "seen from behind is lit as from the front");
            } else if (pname == kLightModelAmbient && vector) {
                memcpy(ff_.scene_ambient, v, sizeof v);
            } else {
                raise(GL_INVALID_ENUM);
            }
            return true;
        }
        if (is_light) {
            const int i = static_cast<int>(target) - static_cast<int>(kLight0);
            // What a colour, a place and a direction are takes a vector, and
            // each quantity has its range.
            const bool many = pname == kAmbient || pname == kDiffuse || pname == kSpecular ||
                              pname == kPosition || pname == kSpotDirection;
            if (i < 0 || i >= FixedFunction::kLights || (many && !vector)) {
                raise(GL_INVALID_ENUM);
                return true;
            }
            const bool fits = many ? true
                              : pname == kSpotExponent ? v[0] >= 0.0f && v[0] <= 128.0f
                              : pname == kSpotCutoff   ? (v[0] >= 0.0f && v[0] <= 90.0f) || v[0] == 180.0f
                                                       : v[0] >= 0.0f;
            if (!fits) {
                raise(GL_INVALID_VALUE);
                return true;
            }
            switch (pname) {
                case kAmbient: memcpy(ff_.light_ambient[i], v, sizeof v); break;
                case kDiffuse: memcpy(ff_.light_diffuse[i], v, sizeof v); break;
                case kSpecular: memcpy(ff_.light_specular[i], v, sizeof v); break;
                case kPosition: {
                    // Transformed by the modelview standing at the call, once,
                    // and kept in eye coordinates from then on. That is the
                    // whole of what makes a light stay where the guest put it
                    // while the camera moves: GL does the multiply here and
                    // never again, so a light set under an identity modelview
                    // is at the eye and one set under the camera matrix is in
                    // the world.
                    const float* mv = ff_.stack[0][ff_.top[0]];
                    for (int r = 0; r < 4; ++r) {
                        ff_.light_position[i][r] = mv[r] * v[0] + mv[4 + r] * v[1] +
                                                   mv[8 + r] * v[2] + mv[12 + r] * v[3];
                    }
                    break;
                }
                case kSpotDirection: {
                    // A direction, so only the rotation applies -- the upper
                    // 3x3 and not the translation.
                    const float* mv = ff_.stack[0][ff_.top[0]];
                    for (int r = 0; r < 3; ++r) {
                        ff_.light_spot_dir[i][r] =
                            mv[r] * v[0] + mv[4 + r] * v[1] + mv[8 + r] * v[2];
                    }
                    break;
                }
                case kSpotExponent: ff_.light_spot_exp[i] = v[0]; break;
                case kSpotCutoff: ff_.light_spot_cutoff[i] = v[0]; break;
                case kConstantAtten: ff_.light_atten[i][0] = v[0]; break;
                case kLinearAtten: ff_.light_atten[i][1] = v[0]; break;
                case kQuadraticAtten: ff_.light_atten[i][2] = v[0]; break;
                default: raise(GL_INVALID_ENUM); break;
            }
            if (trace())
                NSLog(@"ios32:    glLight%d 0x%04x [%.3f %.3f %.3f %.3f]", i, pname,
                      v[0], v[1], v[2], v[3]);
            return true;
        }
        // A material, of which there is only ever one: ES 1.1 accepts only
        // GL_FRONT_AND_BACK for glMaterial, and a colour only as a vector.
        if (target != GL_FRONT_AND_BACK || (pname != kShininess && !vector)) {
            raise(GL_INVALID_ENUM);
            return true;
        }
        switch (pname) {
            case kAmbient: memcpy(ff_.mat_ambient, v, sizeof v); break;
            case kDiffuse: memcpy(ff_.mat_diffuse, v, sizeof v); break;
            case kAmbientAndDiffuse:
                memcpy(ff_.mat_ambient, v, sizeof v);
                memcpy(ff_.mat_diffuse, v, sizeof v);
                break;
            case kSpecular: memcpy(ff_.mat_specular, v, sizeof v); break;
            case kEmission: memcpy(ff_.mat_emission, v, sizeof v); break;
            case kShininess:
                if (v[0] >= 0.0f && v[0] <= 128.0f) ff_.mat_shininess = v[0];
                else raise(GL_INVALID_VALUE);
                break;
            default: raise(GL_INVALID_ENUM); break;
        }
        if (trace())
            NSLog(@"ios32:    glMaterial 0x%04x [%.3f %.3f %.3f %.3f]", pname, v[0],
                  v[1], v[2], v[3]);
        return true;
    }
    // The vertex normal a draw uses when GL_NORMAL_ARRAY is off, which is what
    // a guest drawing flat geometry sets once and leaves.
    case 120:
    if (sym == "_glNormal3f" || sym == "_glNormal3x") {
        ffBegin();
        const bool fixed = sym == "_glNormal3x";
        for (int i = 0; i < 3; ++i) {
            const uint32_t bits = a.u();
            if (fixed) {
                ff_.normal[i] = static_cast<float>(static_cast<int32_t>(bits)) / 65536.0f;
            } else {
                memcpy(&ff_.normal[i], &bits, 4);
            }
        }
        return true;
    }
    case 121:
    if (sym == "_glTexEnvfv") {
        ffBegin();
        GLenum target = a.u();
        GLenum pname = a.u();
        uint32_t params = a.u();
        const float* c = static_cast<const float*>(ptr(params));
        if (!c) return true;
        // GL_TEXTURE_ENV_COLOR is the constant GL_BLEND blends towards and a
        // combiner reads as GL_CONSTANT, and the only vector parameter the
        // environment has. The scalar parameters arrive here too when a guest
        // spells them this way, and are the scalar arm's.
        if (target == kTextureEnv && pname == kTextureEnvColour) {
            for (int i = 0; i < 4; ++i)
                ff_.unit[ff_.active_unit].env_color[i] = std::min(std::max(c[i], 0.0f), 1.0f);
            if (ffWatchOn()) {
                char t[80];
                snprintf(t, sizeof t, "texenv colour %.2f %.2f %.2f %.2f", c[0],
                         c[1], c[2], c[3]);
                static std::unordered_set<std::string> seen;
                if (seen.insert(t).second) NSLog(@"ios32: ffwatch: %s", t);
            }
            return true;
        }
        memcpy(&cpu.r[2], c, sizeof cpu.r[2]);
        return call("_glTexEnvf", cpu, memory, heap, err);
    }
    // The point size array: the one ES 1.1 array with no core ES 2.0 name for
    // the OES suffix strip to find, so it is answered here or the call is an
    // unbridged import that ends the run. It was answered by dropping it, on
    // the reading that nothing drew GL_POINTS at any size but glPointSize's --
    // which made every particle of a CCParticleSystemPoint the same size, and
    // with cocos2d never calling glPointSize, one pixel.
    //
    // It is attribute seven: (type, stride, pointer), one component, a size in
    // pixels -- GL_FLOAT, or GL_FIXED's own scale, and never normalised.
    case 122:
    if (sym == "_glPointSizePointerOES") {
        ffBegin();
        const GLenum type = a.u();
        const GLsizei stride = a.i();
        const uint32_t p = a.u();
        const GLint vbo = boundArrayBuffer();
        const void* addr =
            vbo ? reinterpret_cast<const void*>(static_cast<uintptr_t>(p)) : ptr(p);
        if (trace())
            NSLog(@"ios32:    PointSizePointerOES type %#x stride %d %s %#x", type, stride,
                  vbo ? "offset in vbo" : "client ptr", p);
        array_[7] = {vbo ? 0u : p, stride, 1, type, p, static_cast<unsigned>(vbo), true};
        glVertexAttribPointer(7, 1, type, GL_FALSE, stride, addr);
        return true;
    }
    // Smooth is the default and what every generated variant does: the colour
    // is a varying and the rasteriser interpolates it. GL_FLAT would need a
    // `flat` qualifier, which the ES 2.0 shading language does not have, so it
    // is said out loud rather than pretended.
    //
    // Not returning from here ends the app: a guest sets the shade model once,
    // in the first frame, before it has drawn anything, and with no answer it
    // stops there at "no bridge for _glShadeModel".
    // ---- the rest of ES 1.1's state, read and written
    case 123:
    if (sym == "_glPointSize") {
        ffBegin();
        const GLfloat size = a.f();
        if (size > 0.0f) ff_.point_size = size;
        else raise(GL_INVALID_VALUE);
        return true;
    }
    case 124:
    if (sym == "_glPointParameterf" || sym == "_glPointParameterfv") {
        ffBegin();
        const GLenum pname = a.u();
        const bool vec = sym == "_glPointParameterfv";
        const uint32_t at = vec ? a.u() : 0;
        auto value = [&](int k) -> float {
            if (!vec) return k == 0 ? a.f() : 0.0f;
            return at && memory.regionEnd(at) >= uint64_t(at) + (k + 1) * 4ull ? memory.read<float>(at + k * 4)
                                                                            : 0.0f;
        };
        constexpr GLenum kMin = 0x8126, kMax = 0x8127, kFade = 0x8128, kAtten = 0x8129;
        if (pname == kMin || pname == kMax || pname == kFade) {
            const float v = value(0);
            if (v >= 0.0f) (pname == kMin ? ff_.point_min : pname == kMax ? ff_.point_max : ff_.point_fade) = v;
            else raise(GL_INVALID_VALUE);
        } else if (pname != kAtten || !vec) {
            raise(GL_INVALID_ENUM);
        } else {
            for (int k = 0; k < 3; ++k) ff_.point_atten[k] = value(k);
            if (ff_.point_atten[1] != 0.0f || ff_.point_atten[2] != 0.0f)
                once("point size attenuation is kept but not applied: every point is drawn at "
                     "glPointSize's size");
        }
        return true;
    }
    case 125:
    if (sym == "_glMultiTexCoord4f") {
        ffBegin();
        const GLenum target = a.u();
        const int unit = (int)target - 0x84C0;  // GL_TEXTURE0
        float v[4];
        for (float& f : v) f = a.f();
        if (unit >= 0 && unit < FixedFunction::kTexUnits) memcpy(ff_.texcoord[unit], v, sizeof v);
        return true;
    }
    case 126:
    if (sym == "_glLogicOp") {
        ffBegin();
        const GLenum op = a.u();
        if (op < 0x1500 || op > 0x150F) {
            raise(GL_INVALID_ENUM);
            return true;
        }
        ff_.logic_op = static_cast<int>(op);
        if (op != 0x1503) once("glLogicOp: Metal has no logical operations; drawn as GL_COPY");
        return true;
    }
    // The lights, the materials and the clip planes, read back out of the
    // shim's own state -- a position and a plane in the eye coordinates they
    // were turned into when they were set, which is what GL answers too.
    case 127:
    if (sym == "_glGetLightfv" || sym == "_glGetMaterialfv" || sym == "_glGetClipPlanef") {
        const GLenum which = a.u();
        const GLenum pname = sym == "_glGetClipPlanef" ? 0 : a.u();
        float* out = static_cast<float*>(ptr(a.u()));
        if (!out) return true;
        auto put = [&](const float* v, int n) { memcpy(out, v, n * sizeof(float)); };
        if (sym == "_glGetClipPlanef") {
            const int i = (int)which - (int)kClipPlane0;
            if (i >= 0 && i < FixedFunction::kClipPlanes) put(ff_.clip_plane[i], 4);
            return true;
        }
        if (sym == "_glGetMaterialfv") {
            switch (pname) {
                case 0x1200: put(ff_.mat_ambient, 4); break;
                case 0x1201: put(ff_.mat_diffuse, 4); break;
                case 0x1202: put(ff_.mat_specular, 4); break;
                case 0x1600: put(ff_.mat_emission, 4); break;
                case 0x1601: put(&ff_.mat_shininess, 1); break;
                default: break;
            }
            return true;
        }
        const int i = (int)which - 0x4000;  // GL_LIGHT0
        if (i < 0 || i >= FixedFunction::kLights) return true;
        switch (pname) {
            case 0x1200: put(ff_.light_ambient[i], 4); break;
            case 0x1201: put(ff_.light_diffuse[i], 4); break;
            case 0x1202: put(ff_.light_specular[i], 4); break;
            case 0x1203: put(ff_.light_position[i], 4); break;
            case 0x1204: put(ff_.light_spot_dir[i], 3); break;
            case 0x1205: put(&ff_.light_spot_exp[i], 1); break;
            case 0x1206: put(&ff_.light_spot_cutoff[i], 1); break;
            case 0x1207: put(&ff_.light_atten[i][0], 1); break;
            case 0x1208: put(&ff_.light_atten[i][1], 1); break;
            case 0x1209: put(&ff_.light_atten[i][2], 1); break;
            default: break;
        }
        return true;
    }
    // The texture environment, back out as the enums and numbers it was set
    // with: the mode as GL's own enum, the constant colour, the combiner.
    case 128:
    if (sym == "_glGetTexEnvfv" || sym == "_glGetTexEnviv") {
        const GLenum target = a.u(), pname = a.u();
        const uint32_t at = a.u();
        const bool ints = sym == "_glGetTexEnviv";
        auto put = [&](int k, float v) {
            if (!at || memory.regionEnd(at) < uint64_t(at) + (k + 1) * 4ull) return;
            if (ints) memory.write<uint32_t>(at + k * 4, static_cast<uint32_t>(static_cast<int32_t>(v)));
            else memory.write<float>(at + k * 4, v);
        };
        if (target == kPointSpriteOES && pname == kCoordReplaceOES) {
            put(0, ff_.unit[ff_.active_unit].coord_replace ? 1.0f : 0.0f);
            return true;
        }
        if (target != kTextureEnv) {
            put(0, 0);
            return true;
        }
        const FixedFunction::TexUnit& u = ff_.unit[ff_.active_unit];
        switch (pname) {
            case kTextureEnvMode: put(0, static_cast<float>(kEnvModes[u.env])); break;
            case kTextureEnvColour:
                for (int k = 0; k < 4; ++k) {
                    if (!ints) put(k, u.env_color[k]);
                    else if (memory.regionEnd(at) >= uint64_t(at) + 16)
                        memory.write<uint32_t>(at + k * 4, static_cast<uint32_t>(wholeOfGl(u.env_color[k], true)));
                }
                break;
            case 0x8571: put(0, (float)u.combine_rgb); break;
            case 0x8572: put(0, (float)u.combine_alpha); break;
            case 0x8573: put(0, u.rgb_scale); break;
            case 0x0D1C: put(0, u.alpha_scale); break;
            default:
                if (pname >= 0x8580 && pname <= 0x8582) put(0, (float)u.src_rgb[pname - 0x8580]);
                else if (pname >= 0x8588 && pname <= 0x858A) put(0, (float)u.src_alpha[pname - 0x8588]);
                else if (pname >= 0x8590 && pname <= 0x8592) put(0, (float)u.op_rgb[pname - 0x8590]);
                else if (pname >= 0x8598 && pname <= 0x859A) put(0, (float)u.op_alpha[pname - 0x8598]);
                else put(0, 0);
                break;
        }
        return true;
    }
    case 129:
    if (sym == "_glShadeModel") {
        constexpr GLenum kFlat = 0x1D00, kSmooth = 0x1D01;
        const GLenum model = a.u();
        if (model != kFlat && model != kSmooth) {
            raise(GL_INVALID_ENUM);
            return true;
        }
        ffBegin();
        ff_.shade_model = static_cast<int>(model);
        if (model == kFlat) once("GL_FLAT is drawn smooth: ES 2.0 has no flat "
                                 "interpolation to give it");
        return true;
    }
    // Which palette matrix the transform calls that follow will land on. The
    // matrix mode selects the palette; this selects one of it.
    case 130:
    if (sym == "_glCurrentPaletteMatrixOES") {
        ffBegin();
        GLuint index = a.u();
        // GL_INVALID_VALUE past the end. Said once as well, because
        // the guest asked how many there were before it got here and the
        // answer this gave it is the thing that would be wrong.
        if (index >= FixedFunction::kPalette) {
            raise(GL_INVALID_VALUE);
            once("a guest asked for a palette matrix past the nine this has");
            return true;
        }
        ff_.palette_at = static_cast<int>(index);
        return true;
    }
    // The other half of that pair, and the one an app actually builds a pose
    // with: the guest puts a bone's transform on the modelview stack the
    // ordinary way -- glLoadIdentity, glTranslatef, glRotatef -- selects a
    // palette entry, and copies what it built into it. OES_matrix_palette says
    // it copies to the *current* palette entry, which is why the two are always
    // seen together.
    //
    // It is the only one of the palette entry points that had no answer -- so a
    // guest that got as far as posing a skeleton would have stopped on "no
    // bridge for _glLoadPaletteFromModelViewMatrixOES" rather than drawn it
    // wrong.
    case 131:
    if (sym == "_glLoadPaletteFromModelViewMatrixOES") {
        ffBegin();
        memcpy(ff_.palette[ff_.palette_at], ff_.stack[0][ff_.top[0]],
               16 * sizeof(float));
        return true;
    }
    case 132:
    if (sym == "_glClientActiveTexture") {
        ffBegin();
        const int u = (int)a.u() - (int)GL_TEXTURE0;
        // Not a texture unit's name at all: GL raises GL_INVALID_ENUM and the
        // selector stays where it was. It used to go to the unit this does
        // not model, whose arrays are dropped -- and a guest that restores a
        // selector it read back as zero then lost every texture coordinate
        // array it set from there on.
        if (u < 0 || u >= kTextureEnums) {
            if (!held_gl_error_) held_gl_error_ = GL_INVALID_ENUM;
            return true;
        }
        ff_.client_unit = u > FixedFunction::kTexUnits ? FixedFunction::kTexUnits : u;
        return true;
    }
    case 133:
    if (sym == "_glVertexPointer" || sym == "_glTexCoordPointer" ||
        sym == "_glColorPointer" || sym == "_glMatrixIndexPointerOES" ||
        sym == "_glWeightPointerOES" || sym == "_glNormalPointer") {
        ffBegin();
        // glNormalPointer is the one of the six with no size argument: a
        // normal is always three components, so the spec leaves it out and
        // every other argument moves along one.
        const bool is_normal = sym == "_glNormalPointer";
        GLint size = is_normal ? 3 : a.i();
        GLenum type = a.u();
        GLsizei stride = a.i();
        uint32_t p = a.u();
        // Unit zero's coordinates are attribute one and unit one's are
        // attribute six; a unit this does not model has no attribute, and
        // its array is dropped rather than written over another unit's.
        const int tc_slot = ff_.client_unit == 0   ? 1
                            : ff_.client_unit == 1 ? 6
                                                   : -1;
        int slot = is_normal                           ? 5
                   : sym == "_glVertexPointer"         ? 0
                   : sym == "_glTexCoordPointer"       ? tc_slot
                   : sym == "_glColorPointer"          ? 2
                   : sym == "_glMatrixIndexPointerOES" ? 3
                                                       : 4;
        // A matrix index is a count of matrices and a weight is already a
        // fraction, so neither is normalised either -- an index of 3 arriving
        // as 3/255 would select bone zero for the whole mesh.
        //
        // Colour is the one array whose integer types mean fractions of full
        // brightness rather than counts, so it is the only one normalised on
        // the way in. GL_FIXED carries its own scale and is converted by type.
        // A normal's integer types are fractions too -- GL_BYTE 127 means 1.0 --
        // so it is normalised on the way in for the same reason a colour is.
        GLboolean norm =
            ((slot == 2 || slot == 5) && type != GL_FLOAT && type != GL_FIXED)
                ? GL_TRUE
                : GL_FALSE;
        if (slot < 0) return true;
        const GLint vbo = boundArrayBuffer();
        const void* addr =
            vbo ? reinterpret_cast<const void*>(static_cast<uintptr_t>(p)) : ptr(p);
        if (trace()) {
            NSLog(@"ios32:    %s size %d type %#x stride %d %s %#x", sym.c_str() + 1, size,
                  type, stride, vbo ? "offset in vbo" : "client ptr", p);
        }
        // Kept so a traced draw can decode what is in the array then; see
        // traceArrays. A buffer-backed array is not remembered because its
        // bytes are the driver's by that point and not the guest's.
        // And what a state query reads back, which is the call as it was
        // made: the offset and the buffer for a buffer-backed array.
        array_[slot] = {vbo ? 0u : p, stride, size, type, p, static_cast<unsigned>(vbo), true};
        glVertexAttribPointer(slot, size, type, norm, stride, addr);
        return true;
    }

    // ---- vertex arrays and drawing
    //
    // A vertex array object is a place to keep a whole set of attribute
    // pointers so that one call can put them all back. Both backends have one
    // now: the driver has had them since ES 2.0 under the OES spelling, and
    // metal_gl.mm keeps a set of attributes per name and swaps them on a bind.
    //
    // What was here before handed out names and did nothing with them, on the
    // argument that a guest given zero would conclude the extension was broken
    // and take a worse path. That holds only for a guest that re-specifies its
    // pointers after every bind. A guest that records them once and then relies
    // on the bind -- which is what the object is *for*, and what Unity's GLES3
    // device does per draw -- was drawing with whichever attribute set was last
    // written, which is somebody else's geometry.
    //
    // The core names are what is answered; the OES strip at the top of this
    // function brings glGenVertexArraysOES here, and metal_gl.mm's GL arm picks
    // the spelling the current context has.
    case 134:
    if (sym == "_glGenVertexArrays") {
        GLsizei n = a.i();
        glGenVertexArrays(n, static_cast<GLuint*>(ptr(a.u())));
        return true;
    }
    case 135:
    if (sym == "_glBindVertexArray") {
        glBindVertexArray(a.u());
        // The binding the backend has now, which is the one asked for unless
        // it refused the name; the client arrays follow it. See
        // FixedFunction::vaos.
        GLint bound = 0;
        glGetIntegerv(GL_VERTEX_ARRAY_BINDING_OES, &bound);
        ffSwapVertexArrays(static_cast<uint32_t>(bound));
        return true;
    }
    case 136:
    if (sym == "_glDeleteVertexArrays") {
        GLsizei n = a.i();
        const uint32_t list = a.u();
        glDeleteVertexArrays(n, static_cast<const GLuint*>(ptr(list)));
        // Deleting the bound object binds zero, and a deleted name's arrays
        // are nobody's.
        GLint bound = 0;
        glGetIntegerv(GL_VERTEX_ARRAY_BINDING_OES, &bound);
        ffSwapVertexArrays(static_cast<uint32_t>(bound));
        for (GLsizei i = 0; i < n && list && memory.readable(list + 4u * uint32_t(i), 4); ++i) {
            const uint32_t name = memory.read<uint32_t>(list + 4u * uint32_t(i));
            if (name && name != ff_.vao) ff_.vaos.erase(name);
        }
        return true;
    }
    // Mapping asks for an address the guest can write through, and what either
    // backend hands back is a host address outside the guest's window -- there
    // is no 32-bit name for it. The answer used to be a null pointer for that
    // reason, which is a legal answer and left a guest free to fall back on
    // glBufferSubData; Unity's DataBufferGLES30 has no such fallback.
    //
    // So the guest is given a block of its own window, the mapped range is
    // copied into it, and the unmap copies it back. That is a bounce buffer and
    // costs two copies of the range, which is what glBufferSubData would have
    // cost anyway -- and unlike glBufferSubData it is what the guest asked for.
    //
    // The read direction is not free of meaning: GL_MAP_READ_BIT is served by
    // the copy in, so a guest that maps to read the buffer back gets the bytes
    // rather than an empty block.
    case 137:
    if (sym == "_glMapBufferRange") {
        GLenum target = a.u();
        GLintptr offset = (GLintptr)a.i();
        GLsizeiptr length = (GLsizeiptr)a.i();
        GLbitfield access = a.u();
        // One mapping per buffer, as GL has: a second map of the same buffer
        // is GL_INVALID_OPERATION, which the backend below raises for itself.
        void* host = glMapBufferRange(target, offset, length, access);
        if (!host || length <= 0) { ret(0); return true; }
        uint32_t block = heap.alloc(static_cast<uint32_t>(length));
        if (!block) {
            once("no room in the guest heap for a mapped buffer range");
            glUnmapBuffer(target);
            ret(0);
            return true;
        }
        memcpy(memory.host(block), host, static_cast<size_t>(length));
        mapped_[bufferBoundTo(target)] = {block, host, static_cast<uint32_t>(length), access};
        ret(block);
        return true;
    }
    case 138:
    if (sym == "_glUnmapBuffer") {
        GLenum target = a.u();
        auto it = mapped_.find(bufferBoundTo(target));
        if (it != mapped_.end()) {
            const Mapping& m = it->second;
            // GL_MAP_FLUSH_EXPLICIT_BIT means the guest has already named the
            // ranges it changed and the rest must be left alone; copying the
            // whole thing back would undo a range somebody else wrote.
            if ((m.access & GL_MAP_WRITE_BIT) && !(m.access & GL_MAP_FLUSH_EXPLICIT_BIT))
                memcpy(m.host, memory.host(m.guest), m.length);
            heap.free(m.guest);
            mapped_.erase(it);
        }
        ret(glUnmapBuffer(target));
        return true;
    }
    case 139:
    if (sym == "_glFlushMappedBufferRange") {
        GLenum target = a.u();
        GLintptr offset = (GLintptr)a.i();
        GLsizeiptr length = (GLsizeiptr)a.i();
        auto it = mapped_.find(bufferBoundTo(target));
        if (it != mapped_.end() && offset >= 0 && length > 0 &&
            (uint64_t)offset + (uint64_t)length <= it->second.length) {
            memcpy(static_cast<uint8_t*>(it->second.host) + offset,
                   memory.host(it->second.guest + (uint32_t)offset), (size_t)length);
        }
        glFlushMappedBufferRange(target, offset, length);
        return true;
    }
    // The ES 1.1 spelling, which maps a whole buffer rather than a range. It
    // used to be refused with a null, on the grounds that serving it needs the
    // buffer's size and no app asked. Both halves stopped being true: the GL
    // census finds glMapBufferOES in seven of the staged apps, and the size is
    // the backend's to give now that glGetBufferParameteriv is routed to it. A
    // null here is a guest that writes its geometry into nothing and draws the
    // frame before it, which no log line ever says.
    //
    // (_glUnmapBufferOES needs no line of its own: the OES strip at the top of
    // this function turns it into _glUnmapBuffer, which is answered above and
    // means the same thing -- and it is what copies the guest's block back.)
    case 140:
    if (sym == "_glMapBufferOES" || sym == "_glMapBuffer") {
        GLenum target = a.u();
        GLenum access = a.u();
        GLint size = 0;
        glGetBufferParameteriv(target, GL_BUFFER_SIZE, &size);
        if (size <= 0) { ret(0); return true; }
        // OES_mapbuffer has three access enums where the range spelling has
        // bits; ES 1.1 allows only the write one, but all three are mapped so
        // that a guest which reads gets the bytes rather than an empty block.
        constexpr GLenum kReadOnly = 0x88B8, kReadWrite = 0x88BA;
        GLbitfield bits = access == kReadOnly ? GL_MAP_READ_BIT
                          : access == kReadWrite
                              ? (GL_MAP_READ_BIT | GL_MAP_WRITE_BIT)
                              : GL_MAP_WRITE_BIT;
        void* host = glMapBufferRange(target, 0, size, bits);
        if (!host) { ret(0); return true; }
        uint32_t block = heap.alloc(static_cast<uint32_t>(size));
        if (!block) {
            once("no room in the guest heap for a mapped buffer");
            glUnmapBuffer(target);
            ret(0);
            return true;
        }
        memcpy(memory.host(block), host, static_cast<size_t>(size));
        mapped_[bufferBoundTo(target)] = {block, host, static_cast<uint32_t>(size), bits};
        ret(block);
        return true;
    }
    // Asked of the backend that owns the buffer, not of the real driver, which
    // has never seen it.
    case 141:
    if (sym == "_glGetBufferParameteriv") {
        GLenum target = a.u();
        GLenum pname = a.u();
        glGetBufferParameteriv(target, pname, static_cast<GLint*>(ptr(a.u())));
        return true;
    }
    case 142:
    if (sym == "_glEnableVertexAttribArray") { glEnableVertexAttribArray(a.u()); return true; }
    case 143:
    if (sym == "_glDisableVertexAttribArray") { glDisableVertexAttribArray(a.u()); return true; }
    // The value an attribute takes when it has no array, which the guest sets
    // once and every vertex of every draw then reads.
    case 144:
    if (sym == "_glVertexAttrib4f") {
        GLuint index = a.u();
        float x = a.f(), y = a.f(), z = a.f(), w = a.f();
        glVertexAttrib4f(index, x, y, z, w);
        return true;
    }
    case 145:
    if (sym == "_glVertexAttrib4fv") {
        GLuint index = a.u();
        // Read here rather than handed over: the driver behind this dereferences
        // it without asking, and a guest pointer that is not mapped is a host
        // fault rather than a guest one.
        if (const GLfloat* v = static_cast<const GLfloat*>(ptr(a.u())))
            glVertexAttrib4fv(index, v);
        return true;
    }
    // ---- the rest of ES 2.0, and its extensions; see metal_gl.mm
    case 146:
    if (sym == "_glDepthRangef") {
        const GLfloat n = a.f(), f = a.f();
        glDepthRangef(n, f);
        return true;
    }
    case 147:
    if (sym == "_glBlendColor") {
        const GLfloat r = a.f(), g = a.f(), b = a.f();
        glBlendColor(r, g, b, a.f());
        return true;
    }
    case 148:
    if (sym == "_glCopyTexImage2D") {
        const GLenum target = a.u();
        const GLint level = a.i();
        const GLenum fmt = a.u();
        const GLint x = a.i(), y = a.i();
        const GLsizei w = a.i(), h = a.i();
        glCopyTexImage2D(target, level, fmt, x, y, w, h, a.i());
        return true;
    }
    case 149:
    if (sym == "_glUniformMatrix2fv") {
        const GLint loc = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = static_cast<GLboolean>(a.u());
        glUniformMatrix2fv(loc, count, transpose, static_cast<const GLfloat*>(ptr(a.u())));
        return true;
    }
    // The pointer comes back as the guest gave it: an offset with a buffer
    // bound, and otherwise its own address, which went over as a host one.
    case 150:
    if (sym == "_glGetVertexAttribPointerv") {
        const GLuint index = a.u();
        const GLenum pname = a.u();
        const uint32_t out = a.u();
        void* host = nullptr;
        glGetVertexAttribPointerv(index, pname, &host);
        GLint buffer = 0;
        glGetVertexAttribiv(index, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &buffer);
        const uintptr_t h = reinterpret_cast<uintptr_t>(host);
        const uintptr_t base = reinterpret_cast<uintptr_t>(memory.host(0));
        const uint32_t guest = buffer ? static_cast<uint32_t>(h)
                               : (h >= base && h - base < (1ull << 32)) ? static_cast<uint32_t>(h - base)
                                                                       : 0;
        if (out && memory.regionEnd(out) >= static_cast<uint64_t>(out) + 4) memory.write<uint32_t>(out, guest);
        return true;
    }
    case 151:
    if (sym == "_glGetVertexAttribiv" || sym == "_glGetVertexAttribfv") {
        const GLuint index = a.u();
        const GLenum pname = a.u();
        void* out = ptr(a.u());
        if (sym == "_glGetVertexAttribiv") glGetVertexAttribiv(index, pname, static_cast<GLint*>(out));
        else glGetVertexAttribfv(index, pname, static_cast<GLfloat*>(out));
        return true;
    }
    case 152:
    if (sym == "_glVertexAttrib1f") {
        const GLuint i = a.u();
        glVertexAttrib1f(i, a.f());
        return true;
    }
    case 153:
    if (sym == "_glVertexAttrib2f") {
        const GLuint i = a.u();
        const GLfloat x = a.f();
        glVertexAttrib2f(i, x, a.f());
        return true;
    }
    case 154:
    if (sym == "_glVertexAttrib3f") {
        const GLuint i = a.u();
        const GLfloat x = a.f(), y = a.f();
        glVertexAttrib3f(i, x, y, a.f());
        return true;
    }
    case 155:
    if (sym == "_glVertexAttrib1fv" || sym == "_glVertexAttrib2fv" || sym == "_glVertexAttrib3fv") {
        const GLuint i = a.u();
        const GLfloat* v = static_cast<const GLfloat*>(ptr(a.u()));
        if (sym == "_glVertexAttrib1fv") glVertexAttrib1fv(i, v);
        else if (sym == "_glVertexAttrib2fv") glVertexAttrib2fv(i, v);
        else glVertexAttrib3fv(i, v);
        return true;
    }
    case 156:
    if (sym == "_glStencilMaskSeparate") {
        const GLenum face = a.u();
        glStencilMaskSeparate(face, a.u());
        return true;
    }
    case 157:
    if (sym == "_glSampleCoverage") {
        const GLfloat v = a.f();
        glSampleCoverage(v, static_cast<GLboolean>(a.u()));
        return true;
    }
    case 158:
    if (sym == "_glReleaseShaderCompiler") {
        glReleaseShaderCompiler();
        return true;
    }
