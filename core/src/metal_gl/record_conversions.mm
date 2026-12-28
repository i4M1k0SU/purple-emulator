// Part of core/src/metal_gl.mm: what both backends have to record, and the conversions from GL's enums to Metal's.
// ------------------------------------------ what both backends have to record
//
// Which texture name is bound at which unit, and which names the guest has
// given an image. Everything else in this file is Metal's business and stops at
// FORWARD_IF_GL; these four are noted before it, so they are as true when the
// real driver is answering as when Metal is.
//
// They exist because of one question the ES 1.1 shim has to answer on every
// draw: is the bound texture complete? ES 1.1 switches texturing off for a unit
// whose texture is incomplete and lets the fragment keep its own colour, where
// ES 2.0 -- which is what both backends actually are -- samples opaque black
// and erases the draw. A guest that uploads each frame of a film into a fresh
// texture and deletes the last always has, between the two, a bound name with
// nothing behind it, and the film plays out black.
//
// GL cannot simply be asked. glGetTexLevelParameteriv is ES 3.1 and this is an
// ES 2.0 context, so the guest's own uploads are the only record there can be.
// It is kept here rather than in the shim because gl_dispatch.h routes every GL
// entry point through ios32_gl*, which makes this the one layer every upload
// passes whichever route it arrived by -- the shim sees only what a guest calls
// through it, and the differential harness sets its ES 1.1 textures up with
// direct calls, exactly as a piece of host code would.
//
// Names belong to a session, so metalGlReset throws these away at the start of
// each one whether or not Metal was the backend the last one used.
void noteActiveTexture(GLenum texture) {
    int u = (int)texture - GL_TEXTURE0;
    if (u >= 0 && u < 16) C().active_unit = u;
}

// Whether a target names the cube map, including the six faces: a face is what
// glTexImage2D is given, the target itself is what glBindTexture and
// glTexParameteri are given, and both mean the same binding.
bool isCubeTarget(GLenum target) {
    return target == GL_TEXTURE_CUBE_MAP ||
           (target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X &&
            target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z);
}

// Which face a glTexImage2D target names, in Metal's slice order -- which is
// GL's, +X -X +Y -Y +Z -Z, so the enum's own offset is the answer.
int cubeFace(GLenum target) {
    if (target < GL_TEXTURE_CUBE_MAP_POSITIVE_X || target > GL_TEXTURE_CUBE_MAP_NEGATIVE_Z)
        return 0;
    return (int)(target - GL_TEXTURE_CUBE_MAP_POSITIVE_X);
}

// The texture behind a unit's binding for one of the two targets, or null for
// a name nothing has made. A binding of zero is the context's default texture
// for that target and never null; see GlContext::default_tex.
Tex* unitTexture(GlContext& c, int unit, bool cube) {
    const GLuint name = (cube ? c.unit_cube : c.unit_texture)[unit & 15];
    if (!name) {
        Tex& t = c.default_tex[cube ? 1 : 0];
        t.cube = cube;
        t.bound = true;
        return &t;
    }
    State& s = S();
    auto it = s.textures.find(name);
    return it == s.textures.end() ? nullptr : &it->second;
}

void noteBindTexture(GLenum target, GLuint texture) {
    State& s = S();
    // The binding is this context's; the object is the sharegroup's.
    GlContext& c = C();
    const bool cube = isCubeTarget(target);
    (cube ? c.unit_cube : c.unit_texture)[c.active_unit] = texture;
    if (!texture) return;
    s.texture_names.note(texture);
    Tex& t = s.textures[texture];
    // A name's target is fixed by the bind that first gives it one, and GL
    // refuses a later bind to the other -- which ios32_glBindTexture does
    // before this is reached. The flag is for the descriptor too: a cube map
    // is six slices and a 2D texture is one, and the allocation has to know
    // which before any pixels arrive.
    t.cube = cube;
    t.bound = true;
}

// Level zero with a size is what makes a texture something a draw can sample:
// the pixels may be null and the image is still defined. Not checked against
// glGetError, deliberately -- GL errors are sticky and the guest reads them
// itself, and swallowing one here is how a guest's texture loader came to
// report a failure that had not happened.
void noteTextureImage(GLenum target, GLint level, GLsizei width, GLsizei height) {
    if (level != 0 || width <= 0 || height <= 0) return;
    GlContext& c = C();
    // Whatever the unit holds for the target, the default texture included:
    // an image given with zero bound is an image a draw samples.
    Tex* t = unitTexture(c, c.active_unit, isCubeTarget(target));
    // A cube map is complete only once all six faces have one, so the flag goes
    // up on the sixth rather than the first: a draw that sampled a cube map
    // with two faces would read whatever the allocation happened to hold for
    // the other four, which is not a picture anybody uploaded.
    if (!t) return;
    if (!isCubeTarget(target)) { t->has_image = true; return; }
    t->faces |= 1u << cubeFace(target);
    if (t->faces == 0x3f) t->has_image = true;
}

// What the image just given to level zero is made of, for ES 1.1's texture
// environment: the format glTexImage2D was called with, or for a compressed
// image GL_RGB or GL_RGBA as its format has an alpha or not. Noted beside
// noteTextureImage and for the same reason on both backends. A compressed
// image that is expanded here and handed on to glTexImage2D as RGBA8 is noted
// again afterwards with its own format, which is what the guest gave.
void noteTextureEnvFormat(GLenum target, GLint level, GLenum format) {
    if (level != 0 || isCubeTarget(target)) return;
    GlContext& c = C();
    Tex* t = unitTexture(c, c.active_unit, false);
    if (!t) return;
    switch (format) {
        case GL_ALPHA:
        case GL_RGB:
        case GL_LUMINANCE:
        case GL_LUMINANCE_ALPHA:
            t->env_base = format;
            break;
        // PVRTC without an alpha, and the paletted formats whose palette has
        // none: GL_PALETTE4_RGB8_OES, GL_PALETTE4_R5_G6_B5_OES and the two
        // GL_PALETTE8 forms of them.
        case GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG:
        case GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG:
        case 0x8B90:
        case 0x8B92:
        case 0x8B95:
        case 0x8B97:
            t->env_base = GL_RGB;
            break;
        default:
            t->env_base = GL_RGBA;
            break;
    }
}

// A deleted name has no image and is bound nowhere: GL puts zero in its place
// at every unit that held it. The entry itself is left for the Metal path to
// release, and is harmless on the GL path -- glGenTextures hands deleted names
// straight back out, so the map does not grow.
//
// This context's units, not every context's. GL unbinds the name in the
// context the delete was made on and leaves other contexts' bindings alone --
// which is the rule that matters here, because the thread doing the deleting
// is the loader and the other context is the one drawing the frame.
void noteDeleteTexture(GLuint name) {
    State& s = S();
    auto it = s.textures.find(name);
    if (it != s.textures.end()) it->second.has_image = false;
    GlContext& c = C();
    for (int u = 0; u < 16; ++u) {
        if (c.unit_texture[u] == name) c.unit_texture[u] = 0;
        if (c.unit_cube[u] == name) c.unit_cube[u] = 0;
    }
}

// ------------------------------------------------------------- conversions

MTLBlendFactor blendFactor(GLenum f) {
    switch (f) {
        case GL_ZERO: return MTLBlendFactorZero;
        case GL_ONE: return MTLBlendFactorOne;
        case GL_SRC_COLOR: return MTLBlendFactorSourceColor;
        case GL_ONE_MINUS_SRC_COLOR: return MTLBlendFactorOneMinusSourceColor;
        case GL_DST_COLOR: return MTLBlendFactorDestinationColor;
        case GL_ONE_MINUS_DST_COLOR: return MTLBlendFactorOneMinusDestinationColor;
        case GL_SRC_ALPHA: return MTLBlendFactorSourceAlpha;
        case GL_ONE_MINUS_SRC_ALPHA: return MTLBlendFactorOneMinusSourceAlpha;
        case GL_DST_ALPHA: return MTLBlendFactorDestinationAlpha;
        case GL_ONE_MINUS_DST_ALPHA: return MTLBlendFactorOneMinusDestinationAlpha;
        case GL_SRC_ALPHA_SATURATE: return MTLBlendFactorSourceAlphaSaturated;
        case GL_CONSTANT_COLOR: return MTLBlendFactorBlendColor;
        case GL_ONE_MINUS_CONSTANT_COLOR: return MTLBlendFactorOneMinusBlendColor;
        case GL_CONSTANT_ALPHA: return MTLBlendFactorBlendAlpha;
        case GL_ONE_MINUS_CONSTANT_ALPHA: return MTLBlendFactorOneMinusBlendAlpha;
        default: once("unknown blend factor"); return MTLBlendFactorOne;
    }
}

MTLBlendOperation blendOp(GLenum e) {
    switch (e) {
        case GL_FUNC_ADD: return MTLBlendOperationAdd;
        case GL_FUNC_SUBTRACT: return MTLBlendOperationSubtract;
        case GL_FUNC_REVERSE_SUBTRACT: return MTLBlendOperationReverseSubtract;
        // GL_EXT_blend_minmax, which both of an iPhone's lists name: the
        // smaller and the larger of source and destination, each channel, with
        // the factors not applied -- which is what Metal's two do as well.
        case GL_MIN_EXT: return MTLBlendOperationMin;
        case GL_MAX_EXT: return MTLBlendOperationMax;
        default: once("unknown blend equation"); return MTLBlendOperationAdd;
    }
}

MTLCompareFunction compareFunc(GLenum f) {
    switch (f) {
        case GL_NEVER: return MTLCompareFunctionNever;
        case GL_LESS: return MTLCompareFunctionLess;
        case GL_EQUAL: return MTLCompareFunctionEqual;
        case GL_LEQUAL: return MTLCompareFunctionLessEqual;
        case GL_GREATER: return MTLCompareFunctionGreater;
        case GL_NOTEQUAL: return MTLCompareFunctionNotEqual;
        case GL_GEQUAL: return MTLCompareFunctionGreaterEqual;
        case GL_ALWAYS: return MTLCompareFunctionAlways;
        default: return MTLCompareFunctionLess;
    }
}

MTLSamplerAddressMode wrapMode(GLenum w) {
    switch (w) {
        case GL_REPEAT: return MTLSamplerAddressModeRepeat;
        case GL_MIRRORED_REPEAT: return MTLSamplerAddressModeMirrorRepeat;
        case GL_CLAMP_TO_EDGE: return MTLSamplerAddressModeClampToEdge;
        default: return MTLSamplerAddressModeClampToEdge;
    }
}

MTLColorWriteMask colorWriteMask(uint8_t bits) {
    NSUInteger m = 0;
    if (bits & 1) m |= MTLColorWriteMaskRed;
    if (bits & 2) m |= MTLColorWriteMaskGreen;
    if (bits & 4) m |= MTLColorWriteMaskBlue;
    if (bits & 8) m |= MTLColorWriteMaskAlpha;
    return (MTLColorWriteMask)m;
}

MTLCullMode cullMode(GLenum face) {
    switch (face) {
        case GL_FRONT: return MTLCullModeFront;
        case GL_BACK: return MTLCullModeBack;
        default:
            // GL_FRONT_AND_BACK asks for nothing at all to be rasterised, and
            // Metal has no mode that says so; culling the back is the nearest
            // thing, and it lets through exactly what the guest wanted gone.
            once("culling the front and back faces at once is not implemented");
            return MTLCullModeBack;
    }
}

// The GL type of a float vector with this many components, which the queries
// that describe a linked program have to name and nothing else does.
GLenum floatVectorType(int components) {
    switch (components) {
        case 1: return GL_FLOAT;
        case 2: return GL_FLOAT_VEC2;
        case 3: return GL_FLOAT_VEC3;
        default: return GL_FLOAT_VEC4;
    }
}

// By how many components all its columns have.
GLenum matrixType(int components) {
    switch (components) {
        case 4: return GL_FLOAT_MAT2;
        case 9: return GL_FLOAT_MAT3;
        default: return GL_FLOAT_MAT4;
    }
}

GLenum attributeType(const GlslAttribute& a) {
    return a.locations > 1 ? matrixType(a.components) : floatVectorType(a.components);
}

// How many columns a uniform has, which is how many locations an element of it
// takes: a matrix's, and one of anything else.
int uniformColumns(const GlslUniform& u) {
    if (!u.is_matrix) return 1;
    return u.components == 4 ? 2 : u.components == 9 ? 3 : 4;
}

// How far one column of it is from the next in the uniform buffer: a column of
// three floats is as wide there as one of four.
int uniformColumnStride(const GlslUniform& u) { return u.components == 4 && u.is_matrix ? 8 : 16; }

GLenum uniformType(const GlslUniform& u) {
    if (u.is_cube) return GL_SAMPLER_CUBE;
    if (u.is_shadow) return GL_SAMPLER_2D_SHADOW_EXT;
    if (u.is_sampler) return GL_SAMPLER_2D;
    if (u.is_matrix) return matrixType(u.components);
    if (u.is_bool) {
        switch (u.components) {
            case 1: return GL_BOOL;
            case 2: return GL_BOOL_VEC2;
            case 3: return GL_BOOL_VEC3;
            default: return GL_BOOL_VEC4;
        }
    }
    if (u.is_int) {
        switch (u.components) {
            case 1: return GL_INT;
            case 2: return GL_INT_VEC2;
            case 3: return GL_INT_VEC3;
            default: return GL_INT_VEC4;
        }
    }
    return floatVectorType(u.components);
}

// GL's convention for handing a string back through a buffer the caller sized:
// the result is always terminated within `bufSize`, and `length` counts the
// characters that made it without the terminator. The buffer belongs to the
// guest, so the size it gave is the only thing that may be written through.
void copyString(const std::string& src, GLsizei bufSize, GLsizei* length, GLchar* out) {
    GLsizei n = bufSize > 0 ? std::min<GLsizei>(bufSize - 1, (GLsizei)src.size()) : 0;
    if (out && bufSize > 0) {
        memcpy(out, src.data(), (size_t)n);
        out[n] = 0;
    }
    if (length) *length = n;
}

MTLPrimitiveType primitive(GLenum mode) {
    switch (mode) {
        case GL_POINTS: return MTLPrimitiveTypePoint;
        case GL_LINES: return MTLPrimitiveTypeLine;
        case GL_LINE_STRIP: return MTLPrimitiveTypeLineStrip;
        case GL_TRIANGLES: return MTLPrimitiveTypeTriangle;
        case GL_TRIANGLE_STRIP: return MTLPrimitiveTypeTriangleStrip;
        // The two Metal has no name for arrive here already rewritten into the
        // shape it does have -- see fanOrLoop, which is the only thing that may
        // pass them -- so what is asked for here is what the vertices now are.
        case GL_TRIANGLE_FAN: return MTLPrimitiveTypeTriangle;
        case GL_LINE_LOOP: return MTLPrimitiveTypeLineStrip;
        default: once("unsupported primitive mode"); return MTLPrimitiveTypeTriangle;
    }
}

int glTypeSize(GLenum t) {
    switch (t) {
        case GL_BYTE:
        case GL_UNSIGNED_BYTE: return 1;
        case GL_SHORT:
        case GL_UNSIGNED_SHORT: return 2;
        case GL_FLOAT:
        case GL_FIXED: return 4;
        default: return 0;
    }
}

// One vertex component, widened to float exactly as GL would have.
float readComponent(const uint8_t* p, GLenum type, bool normalized) {
    switch (type) {
        case GL_FLOAT: {
            float v;
            memcpy(&v, p, 4);
            return v;
        }
        case GL_BYTE: {
            int8_t v;
            memcpy(&v, p, 1);
            return normalized ? std::max(v / 127.0f, -1.0f) : float(v);
        }
        case GL_UNSIGNED_BYTE:
            return normalized ? *p / 255.0f : float(*p);
        case GL_SHORT: {
            int16_t v;
            memcpy(&v, p, 2);
            return normalized ? std::max(v / 32767.0f, -1.0f) : float(v);
        }
        case GL_UNSIGNED_SHORT: {
            uint16_t v;
            memcpy(&v, p, 2);
            return normalized ? v / 65535.0f : float(v);
        }
        case GL_FIXED: {
            int32_t v;
            memcpy(&v, p, 4);
            return v / 65536.0f;
        }
        default:
            once("unsupported vertex attribute type");
            return 0.0f;
    }
}
