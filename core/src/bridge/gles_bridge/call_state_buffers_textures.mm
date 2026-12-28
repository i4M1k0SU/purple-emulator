// Part of core/src/bridge/gles_bridge.mm: GlesBridge::call()'s chain: fixed-point and OES spellings, state, clears, blending, buffers and textures.
    // Framebuffer objects arrived in ES 1.1 as an extension and were folded
    // into ES 2.0 unchanged, so an app written across that boundary calls the
    // OES spelling of functions this host already has under their plain names.
    // Same arguments, same meaning -- only the name moved. Tried first and
    // allowed to fail, so that an OES entry point with no core counterpart is
    // still reported under the name the guest actually asked for.
    if (sym.size() > 3 && sym.endsWith("OES") &&
        call(sym.substr(0, sym.size() - 3), cpu, memory, heap, err)) {
        return true;
    }
    // What the prelude answers -- the EXT and APPLE spellings, ES 1.1's
    // fixed-point forms -- it answers by walking tables of names, and every
    // GL call walked them, whatever it was: two dozen strlen calls and as
    // many string compares in front of glDrawElements. Only a name the
    // tables below hold can be answered by them, and each of those enters
    // at kEntryPrelude, so nothing else need look. Entry 0 -- a name the
    // table does not have, or IOS32_SECTIONS=0 -- walks them as before.
    // Every way out of the block returns. See entrySection.
    if (entry == 0 || entry == kEntryPrelude) {
        // The EXT and APPLE spellings of what ES 3.0 folded into the core, which
        // take the same arguments in the same order and mean the same thing, so
        // they are answered as the core entry point. Named one by one rather than
        // stripped like the OES suffix: a suffix two functions share is not a
        // promise that they are the same function.
        static const std::pair<const char*, const char*> kSameAs[] = {
            {"_glMapBufferRangeEXT", "_glMapBufferRange"},
            {"_glFlushMappedBufferRangeEXT", "_glFlushMappedBufferRange"},
            {"_glDrawArraysInstancedEXT", "_glDrawArraysInstanced"},
            {"_glDrawElementsInstancedEXT", "_glDrawElementsInstanced"},
            {"_glVertexAttribDivisorEXT", "_glVertexAttribDivisor"},
            {"_glGenQueriesEXT", "_glGenQueries"},
            {"_glDeleteQueriesEXT", "_glDeleteQueries"},
            {"_glIsQueryEXT", "_glIsQuery"},
            {"_glBeginQueryEXT", "_glBeginQuery"},
            {"_glEndQueryEXT", "_glEndQuery"},
            {"_glGetQueryivEXT", "_glGetQueryiv"},
            {"_glGetQueryObjectuivEXT", "_glGetQueryObjectuiv"},
            {"_glFenceSyncAPPLE", "_glFenceSync"},
            {"_glIsSyncAPPLE", "_glIsSync"},
            {"_glDeleteSyncAPPLE", "_glDeleteSync"},
            {"_glClientWaitSyncAPPLE", "_glClientWaitSync"},
            {"_glWaitSyncAPPLE", "_glWaitSync"},
            {"_glGetInteger64vAPPLE", "_glGetInteger64v"},
            {"_glGetSyncivAPPLE", "_glGetSynciv"},
        };
        for (const auto& [spelled, core] : kSameAs)
            if (sym.str() == spelled) return call(core, cpu, memory, heap, err);

        // ES 1.1's fixed-point forms: the same call with each 16.16 argument made
        // a float where it lies -- in its register, or in the caller's argument
        // words on the stack, which are the caller's to give away -- and then the
        // float form answered. `first` and `count` say which arguments are fixed;
        // an enum in front of them, a pname or a texture unit, crosses as itself.
        struct FixedForm {
            const char* fixed;
            const char* floating;
            uint8_t first, count;
        };
        static constexpr FixedForm kFixedForms[] = {
            {"_glRotatex", "_glRotatef", 0, 4},
            {"_glTranslatex", "_glTranslatef", 0, 3},
            {"_glScalex", "_glScalef", 0, 3},
            {"_glColor4x", "_glColor4f", 0, 4},
            {"_glClearColorx", "_glClearColor", 0, 4},
            {"_glOrthox", "_glOrthof", 0, 6},
            {"_glFrustumx", "_glFrustumf", 0, 6},
            {"_glDepthRangex", "_glDepthRangef", 0, 2},
            {"_glClearDepthx", "_glClearDepthf", 0, 1},
            {"_glLineWidthx", "_glLineWidth", 0, 1},
            {"_glPointSizex", "_glPointSize", 0, 1},
            {"_glPolygonOffsetx", "_glPolygonOffset", 0, 2},
            {"_glSampleCoveragex", "_glSampleCoverage", 0, 1},
            {"_glMultiTexCoord4x", "_glMultiTexCoord4f", 1, 4},
            {"_glPointParameterx", "_glPointParameterf", 1, 1},
        };
        for (const FixedForm& f : kFixedForms) {
            if (sym.str() != f.fixed) continue;
            for (uint32_t i = f.first; i < uint32_t(f.first) + f.count; ++i) {
                uint32_t* word = i < 4 ? &cpu.r[i] : nullptr;
                const uint32_t at = cpu.sp() + (i - 4) * 4;
                const int32_t v = static_cast<int32_t>(word ? *word : memory.read<uint32_t>(at));
                const float fv = v / 65536.0f;
                uint32_t bits;
                memcpy(&bits, &fv, 4);
                if (word) *word = bits;
                else memory.write<uint32_t>(at, bits);
            }
            return call(f.floating, cpu, memory, heap, err);
        }
        // The pointer forms: the values converted into a block of this side's,
        // and the float form handed that instead.
        auto fixedBlock = [&](uint32_t from, int n) -> uint32_t {
            if (!fixed_scratch_) fixed_scratch_ = heap.alloc(64 * 4);
            if (!fixed_scratch_ || !from || memory.regionEnd(from) < uint64_t(from) + n * 4ull) return 0;
            for (int k = 0; k < n; ++k)
                memory.write<float>(fixed_scratch_ + k * 4,
                                 static_cast<int32_t>(memory.read<uint32_t>(from + k * 4)) / 65536.0f);
            return fixed_scratch_;
        };
        if (sym == "_glLoadMatrixx" || sym == "_glMultMatrixx") {
            cpu.r[0] = fixedBlock(cpu.r[0], 16);
            if (!cpu.r[0]) return true;
            return call(sym == "_glLoadMatrixx" ? "_glLoadMatrixf" : "_glMultMatrixf", cpu, memory, heap, err);
        }
        if (sym == "_glPointParameterxv") {
            cpu.r[1] = fixedBlock(cpu.r[1], 3);
            if (!cpu.r[1]) return true;
            return call("_glPointParameterfv", cpu, memory, heap, err);
        }
        // A texture environment vector is the constant colour or a scalar spelled
        // as an array; only the colour is fixed-point, and the integer form's
        // colour is a fraction of the largest int.
        if (sym == "_glTexEnvxv" || sym == "_glTexEnviv") {
            const GLenum target = cpu.r[0], pname = cpu.r[1];
            const uint32_t from = cpu.r[2];
            if (pname == kTextureEnvColour) {
                if (sym == "_glTexEnvxv") {
                    cpu.r[2] = fixedBlock(from, 4);
                } else {
                    if (!fixed_scratch_) fixed_scratch_ = heap.alloc(64 * 4);
                    if (!fixed_scratch_ || memory.regionEnd(from) < uint64_t(from) + 16) return true;
                    for (int k = 0; k < 4; ++k)
                        memory.write<float>(fixed_scratch_ + k * 4,
                                         static_cast<int32_t>(memory.read<uint32_t>(from + k * 4)) /
                                             2147483647.0f);
                    cpu.r[2] = fixed_scratch_;
                }
                if (!cpu.r[2]) return true;
                return call("_glTexEnvfv", cpu, memory, heap, err);
            }
            cpu.r[0] = target;
            cpu.r[1] = pname;
            cpu.r[2] = from && memory.regionEnd(from) >= uint64_t(from) + 4 ? memory.read<uint32_t>(from) : 0;
            return call("_glTexEnvi", cpu, memory, heap, err);
        }
        // And the getters, the other way: the float answer into a block, then
        // each value made 16.16 into the guest's own array. How many values a
        // pname has is said by where the float getter stopped: the block is
        // filled with a sentinel first.
        if (sym == "_glGetFixedv" || sym == "_glGetLightxv" || sym == "_glGetMaterialxv" ||
            sym == "_glGetClipPlanex" || sym == "_glGetTexEnvxv" || sym == "_glGetTexParameterxv") {
            if (!fixed_scratch_) fixed_scratch_ = heap.alloc(64 * 4);
            if (!fixed_scratch_) return true;
            constexpr uint32_t kUnwritten = 0x7FC0DEADu;  // a quiet NaN nobody answers with
            for (int k = 0; k < 64; ++k) memory.write<uint32_t>(fixed_scratch_ + k * 4, kUnwritten);
            const int out_arg = sym == "_glGetFixedv" || sym == "_glGetClipPlanex" ? 1 : 2;
            const uint32_t out = cpu.r[out_arg];
            cpu.r[out_arg] = fixed_scratch_;
            const char* floating = sym == "_glGetFixedv"        ? "_glGetFloatv"
                                   : sym == "_glGetLightxv"     ? "_glGetLightfv"
                                   : sym == "_glGetMaterialxv"  ? "_glGetMaterialfv"
                                   : sym == "_glGetClipPlanex"  ? "_glGetClipPlanef"
                                   : sym == "_glGetTexEnvxv"    ? "_glGetTexEnvfv"
                                                                : "_glGetTexParameterfv";
            const bool enum_valued = sym == "_glGetTexParameterxv";
            if (!call(floating, cpu, memory, heap, err)) return false;
            for (int k = 0; k < 64; ++k) {
                const uint32_t bits = memory.read<uint32_t>(fixed_scratch_ + k * 4);
                if (bits == kUnwritten) break;
                if (!out || memory.regionEnd(out) < uint64_t(out) + (k + 1) * 4ull) break;
                float fv;
                memcpy(&fv, &bits, 4);
                memory.write<uint32_t>(out + k * 4, static_cast<uint32_t>(
                                                     enum_valued ? static_cast<int32_t>(fv)
                                                                 : static_cast<int32_t>(lrintf(fv * 65536.0f))));
            }
            return true;
        }
    }

    // Which renderer the guest ended up on decides what a frame costs, and it
    // is not a property of this code: the simulator can answer glDrawArrays
    // out of a software rasteriser, in which case a profile blames the guest
    // for time the host spent filling triangles on the CPU. Report it once.
    if (!renderer_reported_) {
        renderer_reported_ = true;
        const GLubyte* r = glGetString(GL_RENDERER);
        const GLubyte* v = glGetString(GL_VERSION);
        if (r) NSLog(@"ios32: GL renderer %s | %s", r, v ? (const char*)v : "?");
    }

    // The first calls of a frame loop say everything about whether the guest's
    // renderer got off the ground; after that they are pure noise.
    //
    // IOS32_GLTRACE=first[,count] moves the window somewhere else. What a guest
    // does in its opening frames is not what it does in the frame that is
    // wrong: a guest can draw the thing in question ninety seconds and two
    // million GL calls into a session, and none of what decides how it
    // looks happens before then. The bound is the same counter the session
    // report prints as "N GL calls", so a window is chosen by reading that line
    // rather than by guessing at it.
    auto trace = [&] { return calls_ >= traceFirst() && calls_ < traceFirst() + traceCount(); };
    // IOS32_GLNAMES=1 follows every texture name from the call that made it to
    // the call that destroys it, with the guest address each came from. Two
    // objects that believe they own one name is invisible in a frame and
    // obvious in this.
    auto glNameTrace = [] {
        static bool on = getenv("IOS32_GLNAMES") != nullptr;
        return on;
    };
    if (trace() && sym.startsWith("_gl")) {
        // GL errors are sticky and are noticed long after the call that raised
        // them. Checking on the way *in* attributes the error to the call that
        // actually made it, which is the only form of the information that is
        // any use.
        if (GLenum e = glGetError()) {
            NSLog(@"ios32:    GL error %#x raised by %s", e, last_gl_.c_str());
            // GL keeps the first error until it is asked, and the guest asks.
            if (!held_gl_error_) held_gl_error_ = e;
        }
        last_gl_ = sym;
        NSLog(@"ios32:    gl %s", sym.c_str() + 1);
    }
    ++calls_;
    // Whose state this call reads and writes; see ffFollowContext.
    if (sym.startsWith("_gl")) ffFollowContext();

    // ---- and from here down, one case per arm
    //
    // Every arm below is an `if` whose condition is the names it answers and
    // nothing more, and they used to be asked in order: what a GL call cost
    // was its place in a chain of three hundred, and a guest's ninety
    // thousand calls a second spent a third of the main thread's time
    // finding their arms -- the out-of-line Sym compares, the walk, the
    // tables above -- next to a twentieth doing what they asked for.
    //
    // So each arm has a case of its own and a name enters at the case of the
    // first arm that names it. Every arm before that one names others only,
    // and is false for it, so the chain from there is the chain as it was;
    // the arms fall through into each other as they always did, so an arm
    // that does not return goes on to the next. `entry` is worked out once
    // per import at load (ObjCBridge::classifyImports), or here by the
    // table for a call that names its symbol (the OES and EXT spellings
    // above, gl_diff). 0 is the whole chain.
    //
    // The cases are numbered and the table written by tools/gl_entries.py,
    // and tests/checks/graphics.py holds the two to each other.
    switch (entry) {

    // ---- state
    default:
    case 1:
    if (sym == "_glEnable" || sym == "_glDisable") {
        GLenum c = a.u();
        bool on = sym == "_glEnable";
        // ES 2.0 has no fixed-function texturing to switch, and being asked to
        // raises GL_INVALID_ENUM; the switch itself is one this file keeps, and
        // it decides which shader a fixed-function draw runs. Recording it does
        // not hand the guest to that pipeline, though: apps with shaders of
        // their own still make this call out of habit. Every other entry point
        // below is one ES 2.0 does not have, so only those may claim the guest.
        if (c == GL_TEXTURE_2D) {
            ff_.unit[ff_.active_unit].enabled = on;
            return true;
        }
        // The other switch ES 2.0 has nothing to do with, and the one that says
        // a draw's positions come from the palette rather than from the
        // modelview matrix.
        if (c == kMatrixPalette) {
            ff_.palette_on = on;
            return true;
        }
        // GL_POINT_SPRITE_OES: ES 2.0 has no switch, every point there is a
        // sprite. Kept for ffBind, which gives a point draw the sprite's own
        // coordinates on a unit that asked for them.
        if (c == kPointSpriteOES) {
            ff_.point_sprite_on = on;
            return true;
        }
        // ES 2.0 has no alpha test to switch and raises GL_INVALID_ENUM for
        // being asked; the shim keeps it, and a draw that has it on runs a
        // shader with the comparison compiled in.
        // Which capability, said out loud. The general trace prints the entry
        // point's name and nothing else, so "does this guest ever ask for
        // GL_NORMALIZE" -- the difference between a lit model and a dark one,
        // when its normals do not arrive unit length -- had no line anywhere.
        if (trace()) {
            NSLog(@"ios32:    gl%s %#06x", on ? "Enable" : "Disable", c);
        }
        if (c == kAlphaTest) {
            ff_.alpha_test = on;
            return true;
        }
        // Recorded rather than forwarded: ES 2.0 has no clip planes and raises
        // GL_INVALID_ENUM for being asked about one, which a guest that checks
        // glGetError after every call reads as its own mistake.
        if (c >= kClipPlane0 && c < kClipPlane0 + FixedFunction::kClipPlanes) {
            ff_.clip_on[c - kClipPlane0] = on;
            return true;
        }
        // Fog, on the same terms: ES 2.0 has no fog to switch, the shim keeps
        // it, and a draw with it on runs a shader with the blend compiled in.
        if (c == kFog) {
            ff_.fog_on = on;
            return true;
        }
        // Lighting, and the eight lights it is the master switch for.
        if (c == kLighting) {
            ff_.lighting_on = on;
            return true;
        }
        if (c >= kLight0 && c < kLight0 + FixedFunction::kLights) {
            ff_.light_on[c - kLight0] = on;
            return true;
        }
        if (c == kColorMaterial) {
            ff_.color_material = on;
            return true;
        }
        // GL_NORMALIZE and GL_RESCALE_NORMAL are one bit: rescale is
        // normalize's cheap approximation, exact only for a uniform scale, and
        // doing the exact thing wherever the guest asked for the approximation
        // is right everywhere the approximation was.
        if (c == kNormalize || c == kRescaleNormal) {
            // Each to its own switch. They are separate state in GL and this
            // shim keeps them so: a guest may enable GL_NORMALIZE and disable
            // GL_RESCALE_NORMAL around the same draws, and one flag for both
            // leaves renormalisation off. Normals that arrive well short of
            // unit length then put ndotl at nothing and leave the model lit by
            // the scene's ambient alone.
            (c == kNormalize ? ff_.normalize : ff_.rescale_normal) = on;
            return true;
        }
        // Everything else the fixed-function pipeline could switch and this
        // shim has no answer for -- lighting above all, which a guest may turn
        // off around every sprite it draws. Dropped rather than forwarded: the
        // picture is the same either way, because the shim lights nothing
        // whatever it is told, and forwarding costs a GL_INVALID_ENUM that the
        // next glGetError in the guest reads as its own. See isES2Capability.
        //
        // A number that is no capability of any context is another matter:
        // GL_INVALID_ENUM, as the device answered. Held behind whatever error
        // the backend already had, which GL would have kept first.
        if (!isES2Capability(c)) {
            if (!isKnownCapability(c) && !held_gl_error_) {
                const GLenum before = glGetError();
                held_gl_error_ = before ? before : GL_INVALID_ENUM;
            }
            return true;
        }
        if (on) glEnable(c);
        else glDisable(c);
        return true;
    }
    case 2:
    if (sym == "_glIsEnabled") {
        GLenum c = a.u();
        // The switches the shim keeps for itself, answered out of its own
        // state: asking the driver would raise GL_INVALID_ENUM and tell the
        // guest nothing, because the driver was never the one that recorded
        // them. The client arrays are among them; see es1Enabled.
        if (const int on = es1Enabled(es1Switches(), c); on >= 0) {
            ret(static_cast<uint32_t>(on));
            return true;
        }
        // And the rest of ES 1.1's switches, which were dropped on the way in
        // and so are off. GL_FALSE is the honest answer and the quiet one.
        if (!isES2Capability(c)) { ret(0u); return true; }
        ret(glIsEnabled(c));
        return true;
    }
    case 3:
    if (sym == "_glGetError") {
        // What the trace read out first, if it read anything; and a later
        // error, which GL would not have kept behind it, read out and dropped.
        const GLenum later = glGetError();
        ret(held_gl_error_ ? held_gl_error_ : later);
        held_gl_error_ = 0;
        return true;
    }
    case 4:
    if (sym == "_glClear") {
        GLbitfield mask = a.u();
        // Flush the per-frame FFWATCH trail here: a clear is where a frame
        // begins, so the trail now holds the frame just finished. Deduplicated
        // by the whole frame, so a static screen prints its sequence once.
        if (ffWatchOn()) {
            ffWatchFlushRun();
            if (!ffWatchTrail().empty()) {
                static std::unordered_set<std::string> frames;
                if (frames.insert(ffWatchTrail()).second)
                    NSLog(@"ios32: ffwatch frame: %s", ffWatchTrail().c_str());
                ffWatchTrail().clear();
            }
        }
        if (trace()) {
            // glClear ignores the viewport and honours only the scissor, so a
            // clear that paints part of the screen means the thing being
            // cleared is not the screen.
            GLint fb = 0, vp[4] = {0, 0, 0, 0}, sc[4] = {0, 0, 0, 0};
            glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fb);
            glGetIntegerv(GL_VIEWPORT, vp);
            glGetIntegerv(GL_SCISSOR_BOX, sc);
            NSLog(@"ios32:    glClear %#x | fb %d vp %d %d %d %d scissor %d [%d %d %d %d]",
                  mask, fb, vp[0], vp[1], vp[2], vp[3], glIsEnabled(GL_SCISSOR_TEST),
                  sc[0], sc[1], sc[2], sc[3]);
        }
        glClear(mask);
        if (dump_after_ && dump_on_clear_ && ++draws_ == dump_after_) dumpFrame();
        return true;
    }
    case 5:
    if (sym == "_glClearColor") {
        float r = a.f(), g = a.f(), b = a.f(), al = a.f();
        if (trace()) NSLog(@"ios32:    glClearColor %.3f %.3f %.3f %.3f", r, g, b, al);
        // IOS32_FORCECLEAR paints the clear a colour the guest never asks for.
        // If the dumped frame comes back that colour, everything from the
        // context to the readback is sound and only the draws are missing; if
        // it comes back black, the frame being read is not the one being drawn.
        if (getenv("IOS32_FORCECLEAR")) glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
        else glClearColor(r, g, b, al);
        return true;
    }
    // The depth state said with its values, as glBlendFunc's is below: a
    // draw that a depth test throws away is drawn and invisible, and the
    // trace's "gl glDepthMask" alone cannot say which way it was set.
    case 6:
    if (sym == "_glClearDepthf") {
        const float d = a.f();
        if (trace()) NSLog(@"ios32:    glClearDepthf %g", d);
        glClearDepthf(d);
        return true;
    }
    case 7:
    if (sym == "_glClearStencil") { glClearStencil(a.i()); return true; }
    case 8:
    if (sym == "_glDepthFunc") {
        const GLenum f = a.u();
        if (trace()) NSLog(@"ios32:    glDepthFunc %#x", f);
        glDepthFunc(f);
        return true;
    }
    case 9:
    if (sym == "_glDepthMask") {
        const GLboolean m = static_cast<GLboolean>(a.u());
        if (trace()) NSLog(@"ios32:    glDepthMask %d", (int)m);
        glDepthMask(m);
        return true;
    }
    case 10:
    if (sym == "_glBlendFunc") {
        GLenum s = a.u(), d = a.u();
        // Said here as well as read back at the draw (both backends answer
        // glGetIntegerv(GL_BLEND_SRC_RGB) with the factor in force): the line
        // says which call set the pair the draw trace's "blend src->dst"
        // reports.
        if (trace()) NSLog(@"ios32:    glBlendFunc %#x %#x", s, d);
        glBlendFunc(s, d);
        return true;
    }
    case 11:
    if (sym == "_glBlendEquation") {
        GLenum e = a.u();
        if (trace()) NSLog(@"ios32:    glBlendEquation %#x", e);
        glBlendEquation(e);
        return true;
    }
    case 12:
    if (sym == "_glBlendFuncSeparate") {
        GLenum sr = a.u(), dr = a.u(), sa = a.u();
        glBlendFuncSeparate(sr, dr, sa, a.u());
        return true;
    }
    case 13:
    if (sym == "_glBlendEquationSeparate") {
        GLenum rgb = a.u();
        glBlendEquationSeparate(rgb, a.u());
        return true;
    }
    case 14:
    if (sym == "_glColorMask") {
        GLboolean r = static_cast<GLboolean>(a.u()), g = static_cast<GLboolean>(a.u()),
                  b = static_cast<GLboolean>(a.u());
        glColorMask(r, g, b, static_cast<GLboolean>(a.u()));
        return true;
    }
    case 15:
    if (sym == "_glCullFace") { glCullFace(a.u()); return true; }
    case 16:
    if (sym == "_glFrontFace") { glFrontFace(a.u()); return true; }
    case 17:
    if (sym == "_glPolygonOffset") {
        float factor = a.f();
        glPolygonOffset(factor, a.f());
        return true;
    }
    case 18:
    if (sym == "_glHint") {
        GLenum target = a.u();
        GLenum mode = a.u();
        // ES 2.0 has exactly one hint target, and ES 1.1's other four --
        // perspective correction, point and line smoothing, fog -- name
        // pipeline stages this shim does not have. Advice the driver would
        // refuse to hear is not passed on; see isES2Capability for why an
        // enum the driver refuses is worse than an enum nobody reads. The one
        // OES_standard_derivatives adds, which the list names, is passed on.
        constexpr GLenum kDerivativeHint = 0x8B8B;  // GL_FRAGMENT_SHADER_DERIVATIVE_HINT_OES
        if (target != GL_GENERATE_MIPMAP_HINT && target != kDerivativeHint) return true;
        glHint(target, mode);
        return true;
    }
    case 19:
    if (sym == "_glFinish") { glFinish(); return true; }
    // Not the same call as glFinish, and not a no-op either. An EAGL app
    // flushes before it presents; what that has to mean here is that the work
    // is handed over, not that it is waited for. See flushCommands.
    case 20:
    if (sym == "_glFlush") { glFlush(); return true; }
    case 21:
    if (sym == "_glStencilFunc") {
        GLenum func = a.u();
        GLint ref = a.i();
        glStencilFunc(func, ref, a.u());
        return true;
    }
    case 22:
    if (sym == "_glStencilFuncSeparate") {
        GLenum face = a.u(), func = a.u();
        GLint ref = a.i();
        glStencilFuncSeparate(face, func, ref, a.u());
        return true;
    }
    case 23:
    if (sym == "_glStencilMask") { glStencilMask(a.u()); return true; }
    case 24:
    if (sym == "_glStencilOp") {
        GLenum fail = a.u(), zfail = a.u();
        glStencilOp(fail, zfail, a.u());
        return true;
    }
    case 25:
    if (sym == "_glStencilOpSeparate") {
        GLenum face = a.u(), fail = a.u(), zfail = a.u();
        glStencilOpSeparate(face, fail, zfail, a.u());
        return true;
    }
    // Metal rasterises every line one pixel wide and offers no way to ask for
    // another, so the width goes nowhere; the backend only refuses one that is
    // not a width at all. See ios32_glLineWidth.
    case 26:
    if (sym == "_glLineWidth") { glLineWidth(a.f()); return true; }
    case 27:
    if (sym == "_glPixelStorei") {
        GLenum p = a.u();
        GLint v = a.i();
        if (trace()) NSLog(@"ios32:    glPixelStorei %#x = %d", p, v);
        glPixelStorei(p, v);
        return true;
    }
    case 28:
    if (sym == "_glViewport" || sym == "_glScissor") {
        GLint x = a.i(), y = a.i(), w = a.i(), h = a.i();
        if (trace()) NSLog(@"ios32:    %s %d %d %d %d", sym.c_str() + 1, x, y, w, h);
        if (sym == "_glViewport") glViewport(x, y, w, h);
        else glScissor(x, y, w, h);
        return true;
    }
    case 29:
    if (sym == "_glGetIntegerv") {
        GLenum p = a.u();
        GLint* out = static_cast<GLint*>(ptr(a.u()));
        // The two limits of the matrix palette, which ES 2.0's glGetIntegerv
        // has never heard of and answers with a zero -- and a zero here reads
        // as "this driver cannot skin at all" to the guest that is asking in
        // order to decide whether to.
        if (out && (p == kMaxVertexUnits || p == kMaxPaletteMatrices)) {
            *out = p == kMaxVertexUnits ? FixedFunction::kUnits : FixedFunction::kPalette;
            return true;
        }
        // An ES 1.1 switch read as an integer, and what a client array was
        // described as: the answers glIsEnabled and the gl*Pointer calls
        // would give. Only in a context that has had a fixed-function call --
        // an ES 2.0 guest's queries go where they went.
        if (out && ff_.started) {
            if (const int on = es1Enabled(es1Switches(), p); on >= 0) {
                *out = on;
                return true;
            }
            Es1Array arrays[8];
            es1Arrays(arrays);
            uint32_t v = 0;
            if (!es1PointerName(p) && es1ArrayQuery(arrays, ff_.client_unit, p, &v)) {
                *out = static_cast<GLint>(v);
                return true;
            }
        }
        // The rest of the fixed-function state a guest reads back. Answered
        // from this file's own copy for the reason the constants give: asking
        // the driver raises GL_INVALID_ENUM, and the guest reads that error as
        // its own the next time it checks. The limits are the ones this shim
        // actually honours, not the ones a device would have advertised --
        // except for the lights, where eight is ES 1.1's own minimum and the
        // shim lights nothing whatever it answers, so a guest that sizes an
        // array by it is better served by the number it expects.
        if (out) {
            switch (p) {
                case kMatrixModeQuery:
                    *out = ff_.palette_mode
                               ? static_cast<GLint>(kMatrixPalette)
                               : static_cast<GLint>(kModelview + ff_.mode);
                    return true;
                case kMaxClipPlanes: *out = FixedFunction::kClipPlanes; return true;
                case kMaxLights: *out = 8; return true;
                case kMaxTextureUnits:
                    *out = FixedFunction::kTexUnits;
                    return true;
                // The client selector, which only this shim keeps. Left to
                // the driver it read back as zero, and zero is not a unit: a
                // guest that saves the selector and puts it back afterwards
                // was handing glClientActiveTexture a name it refuses.
                case kClientActiveTexture:
                    *out = static_cast<GLint>(GL_TEXTURE0) + ff_.client_unit;
                    return true;
                case kMaxModelviewStack: *out = FixedFunction::kModelviewDepth; return true;
                case kMaxProjectionStack: *out = FixedFunction::kProjectionDepth; return true;
                case kMaxTextureStack: *out = FixedFunction::kTextureDepth; return true;
                case kAlphaTestFunc: *out = ff_.alpha_func; return true;
                // ES 1.1's names for the blend factors, asked of whichever
                // backend holds them by the names ES 2.0 kept.
                case kBlendSrcQuery: glGetIntegerv(GL_BLEND_SRC_RGB, out); return true;
                case kBlendDstQuery: glGetIntegerv(GL_BLEND_DST_RGB, out); return true;
                default: break;
            }
        }
        glGetIntegerv(p, out);
        return true;
    }
    case 30:
    if (sym == "_glGetFloatv") {
        GLenum p = a.u();
        GLfloat* out = static_cast<GLfloat*>(ptr(a.u()));
        // The three matrix stacks, read back the way a guest that saves and
        // restores its own transform reads them. The top of the stack the
        // pname names, and not the one glMatrixMode happens to be pointing at:
        // GL_PROJECTION_MATRIX means the projection whatever mode is current.
        // The switches and the arrays' descriptions as floats, which is how
        // glGetFixedv reaches them too.
        if (out && ff_.started) {
            if (const int on = es1Enabled(es1Switches(), p); on >= 0) {
                *out = static_cast<GLfloat>(on);
                return true;
            }
            Es1Array arrays[8];
            es1Arrays(arrays);
            uint32_t v = 0;
            if (!es1PointerName(p) && es1ArrayQuery(arrays, ff_.client_unit, p, &v)) {
                *out = static_cast<GLfloat>(v);
                return true;
            }
        }
        if (out) {
            switch (p) {
                case kModelviewMatrix:
                case kProjectionMatrix:
                case kTextureMatrixQuery: {
                    // GL_TEXTURE_MATRIX is the active unit's, the same one
                    // glLoadMatrixf would have written; the other two are
                    // themselves.
                    const int named = static_cast<int>(p - kModelviewMatrix);
                    const int which =
                        named < FixedFunction::kTexStack0
                            ? named
                            : FixedFunction::kTexStack0 + ff_.active_unit;
                    memcpy(out, ff_.stack[which][ff_.top[which]], 16 * sizeof(float));
                    return true;
                }
                case kCurrentColor:
                    memcpy(out, ff_.color, 4 * sizeof(float));
                    return true;
                case kAlphaTestRef: *out = ff_.alpha_ref; return true;
                case kClientActiveTexture:
                    *out = static_cast<GLfloat>(GL_TEXTURE0 + ff_.client_unit);
                    return true;
                case kBlendSrcQuery:
                case kBlendDstQuery: {
                    GLint factor = 0;
                    glGetIntegerv(p == kBlendSrcQuery ? GL_BLEND_SRC_RGB : GL_BLEND_DST_RGB,
                                  &factor);
                    *out = static_cast<GLfloat>(factor);
                    return true;
                }
                // The rest of the integers glGetIntegerv answers above from
                // this shim's own state, converted: the limits and the two
                // modes. ES 2.0 has none of these names, so the backend's
                // answer to them is its zero, and glGetFixedv, which asks
                // here, read "no lights" and "no texture units" where
                // glGetIntegerv said eight and two.
                case kMaxVertexUnits:
                    *out = static_cast<GLfloat>(FixedFunction::kUnits);
                    return true;
                case kMaxPaletteMatrices:
                    *out = static_cast<GLfloat>(FixedFunction::kPalette);
                    return true;
                case kMatrixModeQuery:
                    *out = ff_.palette_mode ? static_cast<GLfloat>(kMatrixPalette)
                                            : static_cast<GLfloat>(kModelview + ff_.mode);
                    return true;
                case kMaxClipPlanes:
                    *out = static_cast<GLfloat>(FixedFunction::kClipPlanes);
                    return true;
                case kMaxLights: *out = 8.0f; return true;
                case kMaxTextureUnits:
                    *out = static_cast<GLfloat>(FixedFunction::kTexUnits);
                    return true;
                case kMaxModelviewStack:
                    *out = static_cast<GLfloat>(FixedFunction::kModelviewDepth);
                    return true;
                case kMaxProjectionStack:
                    *out = static_cast<GLfloat>(FixedFunction::kProjectionDepth);
                    return true;
                case kMaxTextureStack:
                    *out = static_cast<GLfloat>(FixedFunction::kTextureDepth);
                    return true;
                case kAlphaTestFunc: *out = static_cast<GLfloat>(ff_.alpha_func); return true;
                default: break;
            }
        }
        glGetFloatv(p, out);
        return true;
    }
    case 31:
    if (sym == "_glGetBooleanv") {
        GLenum p = a.u();
        GLboolean* out = static_cast<GLboolean*>(ptr(a.u()));
        // The fixed-function state this shim owns, before the driver is asked:
        // ES 2.0 does not know these names and answering GL_INVALID_ENUM
        // leaves the error sitting there for whoever calls glGetError next.
        // The switches first: whether an array or a light is on is the same
        // fact glIsEnabled answers, and the driver's zero for a name it does
        // not know read as "off" to a guest saving the state to restore it.
        if (out && ff_.started) {
            if (const int on = es1Enabled(es1Switches(), p); on >= 0) {
                *out = on ? GL_TRUE : GL_FALSE;
                return true;
            }
            Es1Array arrays[8];
            es1Arrays(arrays);
            uint32_t v = 0;
            if (!es1PointerName(p) && es1ArrayQuery(arrays, ff_.client_unit, p, &v)) {
                *out = v ? GL_TRUE : GL_FALSE;
                return true;
            }
        }
        if (out) {
            switch (p) {
                case kMatrixModeQuery:
                case kAlphaTestFunc:
                case kMaxClipPlanes:
                case kMaxLights:
                case kMaxTextureUnits:
                case kClientActiveTexture:
                    *out = GL_TRUE;  // a non-zero integer read as a boolean
                    return true;
                // A blend factor is an integer too, and GL_ZERO is the one
                // that reads as false.
                case kBlendSrcQuery:
                case kBlendDstQuery: {
                    GLint factor = 0;
                    glGetIntegerv(p == kBlendSrcQuery ? GL_BLEND_SRC_RGB : GL_BLEND_DST_RGB,
                                  &factor);
                    *out = factor ? GL_TRUE : GL_FALSE;
                    return true;
                }
                default: break;
            }
        }
        glGetBooleanv(p, out);
        return true;
    }
    // ES 1.1 only: the pointer a client array was last given, as the guest
    // gave it. The arrays a guest hands glVertexPointer are guest addresses
    // this shim copies out of, so the host pointer the driver would report is
    // not the answer; the address the guest passed is, and the bridge has it
    // (see es1ArrayQuery). It used to be null for every array, on the reading
    // that a caller saving state restores the null it saved -- and the caller
    // that does, an engine's state bracket or a capture library's around a
    // frame, then hands gl*Pointer that null and draws from nothing. An array
    // never described, and a name that is not a pointer's, read null.
    case 32:
    if (sym == "_glGetPointerv") {
        const GLenum p = a.u();
        if (uint32_t* out = static_cast<uint32_t*>(ptr(a.u()))) {
            Es1Array arrays[8];
            es1Arrays(arrays);
            uint32_t v = 0;
            *out = es1PointerName(p) && es1ArrayQuery(arrays, ff_.client_unit, p, &v) ? v : 0;
        }
        return true;
    }
    // The texture environment, which glTexEnvf writes and the generated
    // fragment shader reads. Answered from this file's copy for the same
    // reason glGetIntegerv answers the matrix mode from it.
    case 33:
    if (sym == "_glGetTexEnvfv" || sym == "_glGetTexEnviv") {
        a.u();  // target: GL_TEXTURE_ENV
        GLenum pname = a.u();
        void* out = ptr(a.u());
        if (!out) return true;
        constexpr GLenum kTextureEnvColor = 0x2201;
        if (pname == kTextureEnvMode) {
            static const GLenum kModes[5] = {kEnvModulate, kEnvReplace,
                                             kEnvDecal, kEnvAdd, kEnvCombine};
            const GLenum mode = kModes[ff_.unit[ff_.active_unit].env % 5];
            if (sym == "_glGetTexEnvfv") *static_cast<GLfloat*>(out) = mode;
            else *static_cast<GLint*>(out) = static_cast<GLint>(mode);
        } else if (pname == kTextureEnvColor) {
            // The constant colour is never applied -- GL_BLEND is not one of
            // the four modes above -- so what is reported is the default.
            // Reported from the state now: the combiner reads it as
            // GL_CONSTANT, so it is no longer a value nothing applies.
            for (int i = 0; i < 4; ++i) {
                if (sym == "_glGetTexEnvfv")
                    static_cast<GLfloat*>(out)[i] = ff_.unit[ff_.active_unit].env_color[i];
                else
                    static_cast<GLint*>(out)[i] = static_cast<GLint>(ff_.unit[ff_.active_unit].env_color[i]);
            }
        }
        return true;
    }
    case 34:
    if (sym == "_glGetTexParameteriv") {
        GLenum target = a.u();
        GLenum p = a.u();
        glGetTexParameteriv(target, p, static_cast<GLint*>(ptr(a.u())));
        return true;
    }
    case 35:
    if (sym == "_glGetString") {
        GLenum name = a.u();
        ret(toGuest(reinterpret_cast<const char*>(glGetString(name))));
        return true;
    }

    // ---- buffers
    case 36:
    if (sym == "_glGenBuffers") {
        GLsizei n = a.i();
        glGenBuffers(n, static_cast<GLuint*>(ptr(a.u())));
        return true;
    }
    case 37:
    if (sym == "_glDeleteBuffers") {
        GLsizei n = a.i();
        const GLuint* names = static_cast<const GLuint*>(ptr(a.u()));
        for (GLsizei i = 0; names && i < n; ++i) forgetMapping(heap, names[i]);
        glDeleteBuffers(n, names);
        return true;
    }
    case 38:
    if (sym == "_glBindBuffer") {
        GLenum t = a.u();
        GLuint b = a.u();
        glBindBuffer(t, b);
        return true;
    }
    case 39:
    if (sym == "_glBufferData") {
        GLenum t = a.u();
        GLsizeiptr size = a.i();
        uint32_t data = a.u();
        GLenum usage = a.u();
        if (!mapped_.empty()) forgetMapping(heap, bufferBoundTo(t));
        glBufferData(t, size, ptr(data), usage);
        return true;
    }
    case 40:
    if (sym == "_glBufferSubData") {
        GLenum t = a.u();
        GLintptr offset = a.i();
        GLsizeiptr size = a.i();
        glBufferSubData(t, offset, size, ptr(a.u()));
        return true;
    }

    // ---- textures
    case 41:
    if (sym == "_glGenTextures") {
        GLsizei n = a.i();
        GLuint* out = static_cast<GLuint*>(ptr(a.u()));
        glGenTextures(n, out);
        if (trace() && out && n > 0) {
            NSLog(@"ios32:    glGenTextures -> %u%s", out[0], n > 1 ? " ..." : "");
        }
        if (glNameTrace() && out && n > 0) {
            NSLog(@"ios32: GLNAME gen n=%d -> %u..%u from %#x", n, out[0], out[n - 1],
                  cpu.lr() & ~1u);
        }
        return true;
    }
    case 42:
    if (sym == "_glDeleteTextures") {
        GLsizei n = a.i();
        const GLuint* names = static_cast<const GLuint*>(ptr(a.u()));
        if (glNameTrace() && names && n > 0) {
            std::string list;
            for (GLsizei i = 0; i < n && i < 8; ++i)
                list += (i ? "," : "") + std::to_string(names[i]);
            NSLog(@"ios32: GLNAME del n=%d [%s%s] from %#x", n, list.c_str(),
                  n > 8 ? ",..." : "", cpu.lr() & ~1u);
        }
        glDeleteTextures(n, names);
        return true;
    }
    case 43:
    if (sym == "_glBindTexture") {
        GLenum t = a.u();
        GLuint name = a.u();
        if (trace()) NSLog(@"ios32:    glBindTexture %u", name);
        glBindTexture(t, name);
        return true;
    }
    case 44:
    if (sym == "_glActiveTexture") {
        const GLenum which = a.u();
        ffBegin();
        const int u = (int)which - (int)GL_TEXTURE0;
        // A selector that is no unit's name is refused by GL -- the call below
        // raises the error -- and leaves the active unit where it was, here as
        // there.
        if (u >= 0 && u < kTextureEnums)
            ff_.active_unit = u > FixedFunction::kTexUnits ? FixedFunction::kTexUnits : u;
        glActiveTexture(which);
        return true;
    }
    case 45:
    if (sym == "_glIsTexture") { ret(glIsTexture(a.u())); return true; }
    case 46:
    if (sym == "_glGenerateMipmap") { glGenerateMipmap(a.u()); return true; }
    case 47:
    if (sym == "_glCopyTexSubImage2D") {
        GLenum target = a.u();
        GLint level = a.i(), xoff = a.i(), yoff = a.i(), x = a.i(), y = a.i();
        GLsizei w = a.i(), h = a.i();
        glCopyTexSubImage2D(target, level, xoff, yoff, x, y, w, h);
        return true;
    }
    // ES 1.1's fixed-point spelling. The parameters a texture takes are enums
    // and filter modes rather than quantities, so nothing here is scaled by
    // 65536 and the integer entry point takes it unchanged.
    case 48:
    if (sym == "_glTexParameteri" || sym == "_glTexParameterx") {
        GLenum t = a.u(), p = a.u();
        GLint v = a.i();
        if (trace()) {
            GLint b = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &b);
            NSLog(@"ios32:    %s tex %d %#x = %d", sym.c_str() + 1, b, p, v);
        }
        glTexParameteri(t, p, v);
        return true;
    }
    // The vector forms of the same call. Only one parameter takes more than a
    // single value -- GL_TEXTURE_CROP_RECT_OES, which is four, and which is
    // the whole reason an app of this era reaches for the `v` spelling at all:
    // it is how glDrawTexOES is told which part of the texture to draw.
    //
    // A render timer that calls glTexParameteriv on every tick and finds no
    // bridge has its guest call unwound before anything is drawn -- a black
    // screen and one "no bridge" line per frame in the log.
    case 49:
    if (sym == "_glTexParameteriv" || sym == "_glTexParameterxv" ||
        sym == "_glTexParameterfv") {
        GLenum t = a.u(), p = a.u();
        const void* at = ptr(a.u());
        if (!at) return true;
        const bool crop = p == 0x8B9D /* GL_TEXTURE_CROP_RECT_OES */;
        const int n = crop ? 4 : 1;
        if (sym == "_glTexParameterfv") {
            const GLfloat* v = static_cast<const GLfloat*>(at);
            if (trace())
                NSLog(@"ios32:    glTexParameterfv %#x = %g%s", p, v[0],
                      crop ? " (crop rect)" : "");
            glTexParameterfv(t, p, v);
            return true;
        }
        // ES 1.1's fixed-point spelling shares the integer entry point: what a
        // texture parameter holds is enums, filter modes and a crop rectangle
        // in texels, none of which is scaled by 65536.
        const GLint* v = static_cast<const GLint*>(at);
        if (trace()) {
            std::string list;
            for (int i = 0; i < n; ++i)
                list += (i ? "," : "") + std::to_string(v[i]);
            NSLog(@"ios32:    %s %#x = [%s]", sym.c_str() + 1, p, list.c_str());
        }
        // The crop rectangle stops here. It belongs to GL_OES_draw_texture,
        // which an ES 2.0 context does not have: the driver would answer
        // GL_INVALID_ENUM and store nothing, and a sticky error is a bill the
        // next glGetError caller pays for something it did not do.
        if (crop) {
            DrawTex& d = drawTexBound();
            for (int i = 0; i < 4; ++i) d.crop[i] = v[i];
            return true;
        }
        glTexParameteriv(t, p, v);
        return true;
    }
    // GL_OES_draw_texture's five spellings and their vector forms. The quad is
    // in window coordinates, so the integer entry points are pixel counts and
    // only the fixed-point one is scaled.
    case 50:
    if (sym == "_glDrawTexsOES" || sym == "_glDrawTexiOES" ||
        sym == "_glDrawTexxOES" || sym == "_glDrawTexfOES") {
        float v[5];
        for (int i = 0; i < 5; ++i) {
            if (sym == "_glDrawTexfOES") v[i] = a.f();
            else if (sym == "_glDrawTexxOES") v[i] = a.i() / 65536.0f;
            else v[i] = static_cast<float>(a.i());
        }
        if (trace())
            NSLog(@"ios32:    %s %g %g %g %g %g", sym.c_str() + 1, v[0], v[1],
                  v[2], v[3], v[4]);
        return drawTexOES(v[0], v[1], v[2], v[3], v[4]);
    }
    case 51:
    if (sym == "_glDrawTexsvOES" || sym == "_glDrawTexivOES" ||
        sym == "_glDrawTexxvOES" || sym == "_glDrawTexfvOES") {
        const void* at = ptr(a.u());
        if (!at) return true;
        float v[5];
        for (int i = 0; i < 5; ++i) {
            if (sym == "_glDrawTexfvOES") {
                v[i] = static_cast<const GLfloat*>(at)[i];
            } else if (sym == "_glDrawTexsvOES") {
                v[i] = static_cast<const GLshort*>(at)[i];
            } else {
                const GLint w = static_cast<const GLint*>(at)[i];
                v[i] = sym == "_glDrawTexxvOES" ? w / 65536.0f
                                                : static_cast<float>(w);
            }
        }
        if (trace())
            NSLog(@"ios32:    %s %g %g %g %g %g", sym.c_str() + 1, v[0], v[1],
                  v[2], v[3], v[4]);
        return drawTexOES(v[0], v[1], v[2], v[3], v[4]);
    }
    case 52:
    if (sym == "_glTexParameterf") {
        GLenum t = a.u(), p = a.u();
        float v = a.f();
        if (trace()) {
            GLint b = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &b);
            NSLog(@"ios32:    glTexParameterf tex %d %#x = %g", b, p, v);
        }
        glTexParameterf(t, p, v);
        return true;
    }
    case 53:
    if (sym == "_glTexImage2D") {
        GLenum target = a.u();
        GLint level = a.i(), internal = a.i();
        GLsizei w = a.i(), h = a.i();
        GLint border = a.i();
        GLenum format = a.u(), type = a.u();
        uint32_t pixels = a.u();
        const uint8_t* src = static_cast<const uint8_t*>(ptr(pixels));
        // What GL_OES_draw_texture divides its crop rectangle by. ES 2.0 has
        // no glGetTexLevelParameter to ask a texture how big it is, so the
        // only place the size is ever said is here. Level zero only: the
        // extension samples the base level.
        if (level == 0 && target == GL_TEXTURE_2D) {
            DrawTex& d = drawTexBound();
            d.w = w;
            d.h = h;
        }
        // Under the same bound as every other call in this bridge, and it was
        // not: this one described itself on every upload for the life of the
        // process. What made that expensive is what the description costs --
        // 64 KB read to count non-zero bytes, three NSLogs, two state queries
        // and a glGetError -- against a guest that re-uploads its film frame
        // by frame. Priced at 14 us for the NSLog alone on a Mac with the log
        // going nowhere, and a phone's unified log is dearer. The first 1500
        // GL calls are the ones that say whether the renderer got off the
        // ground; an upload after that is a frame, and there is one every
        // frame.
        // Uploads get a budget of their own rather than sharing the general
        // GL one.
        //
        // The general budget is spent on the first fifteen hundred calls,
        // which is the renderer starting up -- and by then nothing has been
        // uploaded but the splash. Everything worth seeing comes later: a guest
        // that builds its menus by drawing text into a bitmap and uploading it
        // made thirty-six uploads in one session, of which three were recorded
        // and the thirty-three that carried the lettering were not. An upload
        // is rare next to a draw and says more than any ten of them, so it is
        // worth its own count.
        static uint32_t uploads_traced = 0;
        const bool tell = trace() || uploads_traced < 200;
        if (tell) {
            ++uploads_traced;
            // What actually reaches the driver, and whether it is anything but
            // zeros. A texture uploaded from a buffer the guest never filled
            // looks exactly like a texture that was never uploaded.
            uint32_t nonzero = 0;
            uint64_t scanned = 0;
            const uint32_t texel = texelBytes(format, type);
            if (src && texel) {
                uint64_t span = uint64_t(w) * h * texel;
                scanned = span < 65536 ? span : 65536;
                for (uint64_t i = 0; i < scanned; ++i) nonzero += src[i] != 0;
            }
            GLint bound = 0, unit = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
            glGetIntegerv(GL_ACTIVE_TEXTURE, &unit);
            if (glNameTrace()) {
                NSLog(@"ios32: GLNAME tex %d %dx%d from %#x", bound, w, h,
                      cpu.lr() & ~1u);
            }
            // Texture objects belong to a context (or its sharegroup). An
            // upload and a draw that disagree about which context is current
            // touch two different objects with the same name, and the second
            // one is empty.
            NSLog(@"ios32:    glTexImage2D into texture %d (unit %#x, ctx %p): "
                   "level %d %dx%d int %#x fmt %#x type %#x from %#x: %u of the "
                   "first %llu bytes non-zero",
                  bound, unit, (void*)[EAGLContext currentContext], level, w, h,
                  internal, format, type, pixels, nonzero,
                  (unsigned long long)scanned);
            if (src && texel) {
                // The count says how much is non-zero, not what it is. A buffer
                // of plausible-looking noise counts the same as a picture. One
                // texel at a time and never more than the buffer holds: a 1x1
                // upload is three or four bytes, and six four-byte groups of it
                // are twenty bytes of whatever came next.
                const uint64_t texels = uint64_t(w) * h;
                char line[160];
                int at = 0;
                for (uint64_t i = 0; i < 6 && i < texels && at < 130; ++i) {
                    at += snprintf(line + at, sizeof line - at, " ");
                    for (uint32_t b = 0; b < texel; ++b)
                        at += snprintf(line + at, sizeof line - at, "%02x",
                                       src[i * texel + b]);
                }
                NSLog(@"ios32:      first pixels:%s", line);
                const uint64_t mid_at = (uint64_t(h) / 3 * w + w / 3);
                if (mid_at < texels) {
                    const uint8_t* mid = src + mid_at * texel;
                    char m[24];
                    int ma = 0;
                    for (uint32_t b = 0; b < texel; ++b)
                        ma += snprintf(m + ma, sizeof m - ma, "%02x", mid[b]);
                    NSLog(@"ios32:      a third in: %s", m);
                }
            }
        }
        if (getenv("IOS32_TEXDUMP")) {
            GLint bound = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
            dumpTexture(bound, level, w, h, format, type, src);
        }
        glTexImage2D(target, level, internal, w, h, border, format, type, src);
        // Only while tracing, and for the reason the description above is:
        // glGetError is a question for the driver, asked on the frame path.
        // An error raised outside the window is still caught -- the check on
        // the way in to the next GL call is the one that names the culprit.
        if (trace()) {
            if (GLenum e = glGetError()) {
                NSLog(@"ios32:    glTexImage2D REJECTED with %#x (internal %#x)",
                      e, internal);
                if (!held_gl_error_) held_gl_error_ = e;  // the guest asks too
            }
        }
        return true;
    }
    case 54:
    if (sym == "_glTexSubImage2D") {
        GLenum target = a.u();
        GLint level = a.i(), xoff = a.i(), yoff = a.i();
        GLsizei w = a.i(), h = a.i();
        GLenum format = a.u(), type = a.u();
        uint32_t pixels = a.u();
        // Bounded like the rest; see glTexImage2D above. This is the call a
        // video player makes once per frame, or once per strip of one.
        if (trace()) {
            GLint b = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &b);
            const uint8_t* sp = static_cast<const uint8_t*>(ptr(pixels));
            uint32_t nz = 0;
            if (const uint32_t texel = sp ? texelBytes(format, type) : 0) {
                uint64_t span = uint64_t(w) * h * texel;
                uint64_t lim = span < 4096 ? span : 4096;
                for (uint64_t i = 0; i < lim; ++i) nz += sp[i] != 0;
            }
            NSLog(@"ios32:    glTexSubImage2D tex %d at %d,%d %dx%d: %u of first "
                   "4K non-zero", b, xoff, yoff, w, h, nz);
        }
        // A texture filled this way is otherwise invisible to IOS32_TEXDUMP; see
        // dumpSubTexture. Static so a video player's per-frame subimage does not
        // pay for the check when the dump is off.
        static const bool dump = getenv("IOS32_TEXDUMP") != nullptr;
        if (dump && level == 0) {
            GLint bt = 0;
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &bt);
            dumpSubTexture(bt, xoff, yoff, w, h, format, type,
                           static_cast<const uint8_t*>(ptr(pixels)));
        }
        glTexSubImage2D(target, level, xoff, yoff, w, h, format, type, ptr(pixels));
        return true;
    }
