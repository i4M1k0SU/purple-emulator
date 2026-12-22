// OpenGL ES's answers. Of the device: the strings, the extensions and every
// limit of an ES 1.1 and an ES 2.0 context, and the precision of each shader
// type -- which an engine of the era chose its texture sizes and its quality
// by, and which Purple Emulator answers as the GPU of the model it says it
// is, an iPhone 5's being the SGX543's. Of the driver (behaviour): the error
// each refused call raises, the framebuffers it calls complete, which
// shaders compile and link, and the names a program's uniforms and
// attributes are listed by.
//
// A limit is read into a fence, so that how many values were written is in
// the bytes. Lines fw.gles.<what>.

#import "fw_gl.h"

// ES 1.1's own enums, which the ES 2.0 headers do not have.
enum {
    FW_GL_MAX_LIGHTS = 0x0D31,
    FW_GL_MAX_CLIP_PLANES = 0x0D32,
    FW_GL_MAX_MODELVIEW_STACK_DEPTH = 0x0D36,
    FW_GL_MAX_PROJECTION_STACK_DEPTH = 0x0D38,
    FW_GL_MAX_TEXTURE_STACK_DEPTH = 0x0D39,
    FW_GL_MAX_TEXTURE_UNITS = 0x84E2,
    FW_GL_MAX_PALETTE_MATRICES_OES = 0x8842,
    FW_GL_MAX_VERTEX_UNITS_OES = 0x86A4,
    FW_GL_SMOOTH_POINT_SIZE_RANGE = 0x0B12,
    FW_GL_SMOOTH_LINE_WIDTH_RANGE = 0x0B22,
    FW_GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT = 0x84FF,
    FW_GL_MAX_SAMPLES_APPLE = 0x8D57,
    FW_GL_BGRA_EXT = 0x80E1,
    FW_GL_HALF_FLOAT_OES = 0x8D61,
    FW_GL_ETC1_RGB8_OES = 0x8D64,
};

static NSString *glString(GLenum name) {
    const GLubyte *s = glGetString(name);
    const GLenum e = glGetError();
    return DPJObject(@"value", s ? DPJCStr((const char *)s) : @"null", @"e", DPJHex32(e), nil);
}

DP_CASE(fw_gles_strings, device) {
    const struct {
        const char *name;
        EAGLRenderingAPI api;
    } apis[] = {{"ES1", kEAGLRenderingAPIOpenGLES1}, {"ES2", kEAGLRenderingAPIOpenGLES2}, {"ES3", (EAGLRenderingAPI)3}};
    for (int i = 0; i < 3; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.gles.strings.%s", apis[i].name];
        const EAGLRenderingAPI api = apis[i].api;
        FWTry(c, name.UTF8String, ^{
            EAGLContext *before = nil;
            EAGLContext *cx = FWGLBegin(api, &before);
            if (!cx) {
                [EAGLContext setCurrentContext:before];
                DPReport(c, name.UTF8String, NO, nil, DPJObject(@"context", DPJBool(NO), nil));
                return;
            }
            glGetError();
            NSString *out = DPJObject(@"context", DPJBool(YES), @"API", DPJInt(cx.API),
                                      @"VENDOR", glString(GL_VENDOR), @"RENDERER", glString(GL_RENDERER),
                                      @"VERSION", glString(GL_VERSION),
                                      @"SHADING_LANGUAGE_VERSION", glString(GL_SHADING_LANGUAGE_VERSION),
                                      @"EXTENSIONS", glString(GL_EXTENSIONS), nil);
            FWGLEnd(before);
            DPReport(c, name.UTF8String, YES, nil, out);
        });
    }
}

typedef struct {
    const char *name;
    GLenum pname;
    BOOL asFloat;
} FWLimit;

static const FWLimit es2Limits[] = {
    {"MAX_TEXTURE_SIZE", GL_MAX_TEXTURE_SIZE, NO},
    {"MAX_CUBE_MAP_TEXTURE_SIZE", GL_MAX_CUBE_MAP_TEXTURE_SIZE, NO},
    {"MAX_RENDERBUFFER_SIZE", GL_MAX_RENDERBUFFER_SIZE, NO},
    {"MAX_VERTEX_ATTRIBS", GL_MAX_VERTEX_ATTRIBS, NO},
    {"MAX_VERTEX_UNIFORM_VECTORS", GL_MAX_VERTEX_UNIFORM_VECTORS, NO},
    {"MAX_FRAGMENT_UNIFORM_VECTORS", GL_MAX_FRAGMENT_UNIFORM_VECTORS, NO},
    {"MAX_VARYING_VECTORS", GL_MAX_VARYING_VECTORS, NO},
    {"MAX_TEXTURE_IMAGE_UNITS", GL_MAX_TEXTURE_IMAGE_UNITS, NO},
    {"MAX_VERTEX_TEXTURE_IMAGE_UNITS", GL_MAX_VERTEX_TEXTURE_IMAGE_UNITS, NO},
    {"MAX_COMBINED_TEXTURE_IMAGE_UNITS", GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS, NO},
    {"MAX_VIEWPORT_DIMS", GL_MAX_VIEWPORT_DIMS, NO},
    {"ALIASED_POINT_SIZE_RANGE.int", GL_ALIASED_POINT_SIZE_RANGE, NO},
    {"ALIASED_POINT_SIZE_RANGE.float", GL_ALIASED_POINT_SIZE_RANGE, YES},
    {"ALIASED_LINE_WIDTH_RANGE.int", GL_ALIASED_LINE_WIDTH_RANGE, NO},
    {"ALIASED_LINE_WIDTH_RANGE.float", GL_ALIASED_LINE_WIDTH_RANGE, YES},
    {"SUBPIXEL_BITS", GL_SUBPIXEL_BITS, NO},
    {"NUM_COMPRESSED_TEXTURE_FORMATS", GL_NUM_COMPRESSED_TEXTURE_FORMATS, NO},
    {"NUM_SHADER_BINARY_FORMATS", GL_NUM_SHADER_BINARY_FORMATS, NO},
    {"SHADER_COMPILER", GL_SHADER_COMPILER, NO},
    {"MAX_SAMPLES_APPLE", FW_GL_MAX_SAMPLES_APPLE, NO},
    {"MAX_TEXTURE_MAX_ANISOTROPY_EXT.float", FW_GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT, YES},
    {"RED_BITS", GL_RED_BITS, NO},
    {"ALPHA_BITS", GL_ALPHA_BITS, NO},
    {"DEPTH_BITS", GL_DEPTH_BITS, NO},
    {"STENCIL_BITS", GL_STENCIL_BITS, NO},
    {"SAMPLE_BUFFERS", GL_SAMPLE_BUFFERS, NO},
    {"IMPLEMENTATION_COLOR_READ_FORMAT", GL_IMPLEMENTATION_COLOR_READ_FORMAT, NO},
    {"IMPLEMENTATION_COLOR_READ_TYPE", GL_IMPLEMENTATION_COLOR_READ_TYPE, NO},
    {"LINE_WIDTH.float", GL_LINE_WIDTH, YES},
    {"PACK_ALIGNMENT", GL_PACK_ALIGNMENT, NO},
    {"UNPACK_ALIGNMENT", GL_UNPACK_ALIGNMENT, NO},
};

static const FWLimit es1Limits[] = {
    {"MAX_TEXTURE_UNITS", FW_GL_MAX_TEXTURE_UNITS, NO},
    {"MAX_LIGHTS", FW_GL_MAX_LIGHTS, NO},
    {"MAX_CLIP_PLANES", FW_GL_MAX_CLIP_PLANES, NO},
    {"MAX_MODELVIEW_STACK_DEPTH", FW_GL_MAX_MODELVIEW_STACK_DEPTH, NO},
    {"MAX_PROJECTION_STACK_DEPTH", FW_GL_MAX_PROJECTION_STACK_DEPTH, NO},
    {"MAX_TEXTURE_STACK_DEPTH", FW_GL_MAX_TEXTURE_STACK_DEPTH, NO},
    {"MAX_TEXTURE_SIZE", GL_MAX_TEXTURE_SIZE, NO},
    {"MAX_VIEWPORT_DIMS", GL_MAX_VIEWPORT_DIMS, NO},
    {"MAX_PALETTE_MATRICES_OES", FW_GL_MAX_PALETTE_MATRICES_OES, NO},
    {"MAX_VERTEX_UNITS_OES", FW_GL_MAX_VERTEX_UNITS_OES, NO},
    {"MAX_RENDERBUFFER_SIZE_OES", GL_MAX_RENDERBUFFER_SIZE, NO},
    {"ALIASED_POINT_SIZE_RANGE.float", GL_ALIASED_POINT_SIZE_RANGE, YES},
    {"SMOOTH_POINT_SIZE_RANGE.float", FW_GL_SMOOTH_POINT_SIZE_RANGE, YES},
    {"ALIASED_LINE_WIDTH_RANGE.float", GL_ALIASED_LINE_WIDTH_RANGE, YES},
    {"SMOOTH_LINE_WIDTH_RANGE.float", FW_GL_SMOOTH_LINE_WIDTH_RANGE, YES},
    {"SUBPIXEL_BITS", GL_SUBPIXEL_BITS, NO},
    {"NUM_COMPRESSED_TEXTURE_FORMATS", GL_NUM_COMPRESSED_TEXTURE_FORMATS, NO},
    {"MAX_SAMPLES_APPLE", FW_GL_MAX_SAMPLES_APPLE, NO},
    {"MAX_TEXTURE_MAX_ANISOTROPY_EXT.float", FW_GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT, YES},
};

// Every limit of a list into a fence each: {"limit": {"bytes", "values",
// "e"}}, the values the first two words read as the type asked.
static NSString *limits(const FWLimit *list, size_t n) {
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < n; i++) {
        DPFence f;
        uint8_t *slot = DPFenceArm(&f);
        glGetError();
        if (list[i].asFloat) glGetFloatv(list[i].pname, (GLfloat *)slot);
        else glGetIntegerv(list[i].pname, (GLint *)slot);
        const GLenum e = glGetError();
        NSString *values = list[i].asFloat
                               ? DPJArray(@[ DPJDouble(((GLfloat *)slot)[0]), DPJDouble(((GLfloat *)slot)[1]) ])
                               : DPJArray(@[ DPJInt(((GLint *)slot)[0]), DPJInt(((GLint *)slot)[1]) ]);
        [out addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(list[i].name),
                                                  DPJObject(@"bytes", DPJStr(DPFenceHex(&f, 8)), @"values", values,
                                                            @"e", DPJHex32(e), nil)]];
    }
    return [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]];
}

static NSString *compressedFormats(void) {
    GLint n = 0;
    glGetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS, &n);
    NSMutableArray *out = [NSMutableArray array];
    if (n > 0 && n <= 64) {
        GLint formats[64];
        glGetIntegerv(GL_COMPRESSED_TEXTURE_FORMATS, formats);
        for (GLint i = 0; i < n; i++) [out addObject:DPJHex32((uint32_t)formats[i])];
    }
    glGetError();
    return DPJArray(out);
}

DP_CASE(fw_gles_limits, device) {
    FWTry(c, "fw.gles.limits.ES2", ^{
        EAGLContext *before = nil;
        if (!FWGLBegin(kEAGLRenderingAPIOpenGLES2, &before)) {
            [EAGLContext setCurrentContext:before];
            DPReport(c, "fw.gles.limits.ES2", NO, nil, @"null");
            return;
        }
        NSString *none = limits(es2Limits, sizeof es2Limits / sizeof es2Limits[0]);
        NSString *formats = compressedFormats();
        FWFramebuffer fb = FWGLFramebuffer(4, 4, YES);
        NSString *bound = limits(es2Limits, sizeof es2Limits / sizeof es2Limits[0]);
        const GLenum status = fb.status;
        FWGLFramebufferDelete(&fb);
        FWGLEnd(before);
        DPReport(c, "fw.gles.limits.ES2", YES, nil,
                 DPJObject(@"noFramebuffer", none, @"rgba8Depth24Framebuffer", bound, @"framebufferStatus",
                           DPJHex32(status), @"COMPRESSED_TEXTURE_FORMATS", formats, nil));
    });
    FWTry(c, "fw.gles.limits.ES1", ^{
        EAGLContext *before = nil;
        if (!FWGLBegin(kEAGLRenderingAPIOpenGLES1, &before)) {
            [EAGLContext setCurrentContext:before];
            DPReport(c, "fw.gles.limits.ES1", NO, nil, @"null");
            return;
        }
        NSString *all = limits(es1Limits, sizeof es1Limits / sizeof es1Limits[0]);
        NSString *formats = compressedFormats();
        FWGLEnd(before);
        DPReport(c, "fw.gles.limits.ES1", YES, nil, DPJObject(@"limits", all, @"COMPRESSED_TEXTURE_FORMATS", formats, nil));
    });
    FWTry(c, "fw.gles.shaderPrecision", ^{
        EAGLContext *before = nil;
        if (!FWGLBegin(kEAGLRenderingAPIOpenGLES2, &before)) {
            [EAGLContext setCurrentContext:before];
            DPReport(c, "fw.gles.shaderPrecision", NO, nil, @"null");
            return;
        }
        const GLenum shaders[] = {GL_VERTEX_SHADER, GL_FRAGMENT_SHADER};
        const GLenum precisions[] = {GL_LOW_FLOAT, GL_MEDIUM_FLOAT, GL_HIGH_FLOAT, GL_LOW_INT, GL_MEDIUM_INT, GL_HIGH_INT};
        const char *names[] = {"lowFloat", "mediumFloat", "highFloat", "lowInt", "mediumInt", "highInt"};
        NSMutableArray *out = [NSMutableArray array];
        for (int s = 0; s < 2; s++)
            for (int p = 0; p < 6; p++) {
                DPFence f;
                GLint *range = DPFenceArm(&f);
                GLint precision = -1;
                glGetShaderPrecisionFormat(shaders[s], precisions[p], range, &precision);
                [out addObject:[NSString stringWithFormat:@"\"%s.%s\":%@", s ? "fragment" : "vertex", names[p],
                                                          DPJObject(@"range", DPJArray(@[ DPJInt(range[0]), DPJInt(range[1]) ]),
                                                                    @"precision", DPJInt(precision),
                                                                    @"bytes", DPJStr(DPFenceHex(&f, 8)),
                                                                    @"e", DPJHex32(glGetError()), nil)]];
            }
        FWGLEnd(before);
        DPReport(c, "fw.gles.shaderPrecision", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });
}

// ------------------------------------------------------------------ the driver's refusals

DP_CASE(fw_gles_errors, behaviour) {
    EAGLContext *before = nil;
    if (!FWGLBegin(kEAGLRenderingAPIOpenGLES2, &before)) {
        [EAGLContext setCurrentContext:before];
        DPSkip(c, "fw.gles.errors", "no ES 2.0 context");
        return;
    }
    FWTry(c, "fw.gles.errors", ^{
        NSMutableArray *out = [NSMutableArray array];
        void (^step)(NSString *) = ^(NSString *what) {
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(what), DPJHex32(glGetError())]];
        };
        static uint8_t pixels[64 * 4];
        step(@"initial");
        GLuint tex = 0;
        glGenTextures(1, &tex);
        glBindTexture(GL_TEXTURE_2D, tex);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 3, 5, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
        step(@"texImage.npot3x5");
        glGenerateMipmap(GL_TEXTURE_2D);
        step(@"generateMipmap.npot");
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_REPEAT);
        step(@"wrapRepeat.npot");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGB, GL_UNSIGNED_BYTE, pixels);
        step(@"texImage.internalRGBA.formatRGB");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_FLOAT, pixels);
        step(@"texImage.float");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, FW_GL_HALF_FLOAT_OES, pixels);
        step(@"texImage.halfFloat");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 8192, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
        step(@"texImage.width8192");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
        glTexImage2D(GL_TEXTURE_2D, -1, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
        step(@"texImage.level-1");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, FW_GL_BGRA_EXT, GL_UNSIGNED_BYTE, pixels);
        step(@"texImage.internalRGBA.formatBGRA");
        glTexImage2D(GL_TEXTURE_2D, 0, FW_GL_BGRA_EXT, 2, 2, 0, FW_GL_BGRA_EXT, GL_UNSIGNED_BYTE, pixels);
        step(@"texImage.internalBGRA.formatBGRA");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_LUMINANCE_ALPHA, 2, 2, 0, GL_LUMINANCE_ALPHA, GL_UNSIGNED_BYTE, pixels);
        step(@"texImage.luminanceAlpha");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, 2, 2, 0, GL_RGB, GL_UNSIGNED_SHORT_5_6_5, pixels);
        step(@"texImage.rgb565");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_SHORT_5_6_5, pixels);
        step(@"texImage.rgba.type565");
        glCompressedTexImage2D(GL_TEXTURE_2D, 0, GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 8, 8, 0, 31, pixels);
        step(@"compressed.pvrtc4.8x8.size31");
        glCompressedTexImage2D(GL_TEXTURE_2D, 0, GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 8, 16, 0, 64, pixels);
        step(@"compressed.pvrtc4.8x16");
        glCompressedTexImage2D(GL_TEXTURE_2D, 0, GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 12, 12, 0, 72, pixels);
        step(@"compressed.pvrtc4.12x12");
        glCompressedTexImage2D(GL_TEXTURE_2D, 0, 0x1234, 4, 4, 0, 8, pixels);
        step(@"compressed.format0x1234");
        glCompressedTexImage2D(GL_TEXTURE_2D, 0, FW_GL_ETC1_RGB8_OES, 4, 4, 0, 8, pixels);
        step(@"compressed.etc1");
        glTexSubImage2D(GL_TEXTURE_2D, 0, 1, 1, 2, 2, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
        step(@"texSubImage.outside1x1");
        glTexParameteri(GL_TEXTURE_2D, 0x1234, 0);
        step(@"texParameter.pname0x1234");
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_CLAMP_TO_EDGE);
        step(@"texParameter.minFilterClamp");
        GLuint cube = 0;
        glGenTextures(1, &cube);
        glBindTexture(GL_TEXTURE_CUBE_MAP, cube);
        glBindTexture(GL_TEXTURE_2D, cube);
        step(@"bindTexture.cubeAs2D");
        glUseProgram(999);
        step(@"useProgram.999");
        glUniform1f(-1, 1);
        step(@"uniform.location-1");
        glDrawArrays(GL_TRIANGLES, 0, 3);
        step(@"drawArrays.noProgram");
        glEnable(0x1234);
        step(@"enable.0x1234");
        glVertexAttribPointer(99, 2, GL_FLOAT, GL_FALSE, 0, pixels);
        step(@"vertexAttribPointer.index99");
        glPixelStorei(GL_UNPACK_ALIGNMENT, 3);
        step(@"pixelStore.alignment3");
        glLineWidth(0);
        step(@"lineWidth.0");
        glViewport(0, 0, -1, 1);
        step(@"viewport.width-1");
        glEnable(0x1234);
        glUseProgram(999);
        [out addObject:[NSString stringWithFormat:@"\"twoErrors\":[%@,%@,%@]", DPJHex32(glGetError()), DPJHex32(glGetError()),
                                                  DPJHex32(glGetError())]];
        glDeleteTextures(1, &tex);
        glDeleteTextures(1, &cube);
        GLuint zero = 0;
        glDeleteTextures(1, &zero);
        step(@"deleteTextures.0");

        // Reading back: the format pairs a framebuffer gives, and others.
        FWFramebuffer fb = FWGLFramebuffer(2, 2, NO);
        GLint readFormat = 0, readType = 0;
        glGetIntegerv(GL_IMPLEMENTATION_COLOR_READ_FORMAT, &readFormat);
        glGetIntegerv(GL_IMPLEMENTATION_COLOR_READ_TYPE, &readType);
        step(@"readFormat");
        [out addObject:[NSString stringWithFormat:@"\"readFormat.value\":[%@,%@]", DPJHex32((uint32_t)readFormat),
                                                  DPJHex32((uint32_t)readType)]];
        glReadPixels(0, 0, 2, 2, GL_RGB, GL_UNSIGNED_BYTE, pixels);
        step(@"readPixels.rgb");
        glReadPixels(0, 0, 2, 2, FW_GL_BGRA_EXT, GL_UNSIGNED_BYTE, pixels);
        step(@"readPixels.bgra");
        glReadPixels(0, 0, 2, 2, GL_RGBA, GL_UNSIGNED_SHORT_4_4_4_4, pixels);
        step(@"readPixels.rgba4444");
        FWGLFramebufferDelete(&fb);

        // Which framebuffers are complete.
        const struct {
            const char *name;
            GLenum storage;
            BOOL texture;
            GLsizei w, h;
        } attachments[] = {{"none", 0, NO, 4, 4},
                           {"rgba8Renderbuffer", GL_RGBA8_OES, NO, 4, 4},
                           {"rgb565Renderbuffer", GL_RGB565, NO, 4, 4},
                           {"rgba4Renderbuffer", GL_RGBA4, NO, 4, 4},
                           {"rgb5a1Renderbuffer", GL_RGB5_A1, NO, 4, 4},
                           {"depth16Only", GL_DEPTH_COMPONENT16, NO, 4, 4},
                           {"rgbaTexture.npot3x5", GL_RGBA, YES, 3, 5},
                           {"rgbTexture", GL_RGB, YES, 4, 4},
                           {"luminanceTexture", GL_LUMINANCE, YES, 4, 4},
                           {"alphaTexture", GL_ALPHA, YES, 4, 4}};
        for (size_t i = 0; i < sizeof attachments / sizeof attachments[0]; i++) {
            GLuint fbo = 0, rb = 0, t = 0;
            glGenFramebuffers(1, &fbo);
            glBindFramebuffer(GL_FRAMEBUFFER, fbo);
            if (attachments[i].texture) {
                glGenTextures(1, &t);
                glBindTexture(GL_TEXTURE_2D, t);
                glTexImage2D(GL_TEXTURE_2D, 0, attachments[i].storage, attachments[i].w, attachments[i].h, 0,
                             attachments[i].storage, GL_UNSIGNED_BYTE, NULL);
                glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 0);
            } else if (attachments[i].storage) {
                glGenRenderbuffers(1, &rb);
                glBindRenderbuffer(GL_RENDERBUFFER, rb);
                glRenderbufferStorage(GL_RENDERBUFFER, attachments[i].storage, attachments[i].w, attachments[i].h);
                glFramebufferRenderbuffer(GL_FRAMEBUFFER,
                                          attachments[i].storage == GL_DEPTH_COMPONENT16 ? GL_DEPTH_ATTACHMENT : GL_COLOR_ATTACHMENT0,
                                          GL_RENDERBUFFER, rb);
            }
            const GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
            [out addObject:[NSString stringWithFormat:@"\"framebuffer.%s\":%@", attachments[i].name,
                                                      DPJObject(@"status", DPJHex32(status), @"e", DPJHex32(glGetError()), nil)]];
            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            if (t) glDeleteTextures(1, &t);
            if (rb) glDeleteRenderbuffers(1, &rb);
            glDeleteFramebuffers(1, &fbo);
        }
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        glGetError();
        DPReport(c, "fw.gles.errors", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });
    FWGLEnd(before);
}

// ------------------------------------------------------------------ shaders

static NSString *shaderAnswer(const char *fragment, BOOL uniforms) {
    GLint vsOK = 0, vsLog = 0, fsOK = 0, fsLog = 0, linked = 0;
    GLuint vs = FWGLShader(GL_VERTEX_SHADER, FWGLVertexSource, &vsOK, &vsLog);
    GLuint fs = FWGLShader(GL_FRAGMENT_SHADER, fragment, &fsOK, &fsLog);
    GLuint p = glCreateProgram();
    glAttachShader(p, vs);
    glAttachShader(p, fs);
    glLinkProgram(p);
    glGetProgramiv(p, GL_LINK_STATUS, &linked);
    NSString *more = @"null";
    if (linked && uniforms) {
        GLint count = 0, attribs = 0;
        glGetProgramiv(p, GL_ACTIVE_UNIFORMS, &count);
        glGetProgramiv(p, GL_ACTIVE_ATTRIBUTES, &attribs);
        NSMutableArray *list = [NSMutableArray array], *alist = [NSMutableArray array];
        for (GLint i = 0; i < count && i < 16; i++) {
            char name[64] = {0};
            GLint size = 0;
            GLenum type = 0;
            glGetActiveUniform(p, (GLuint)i, sizeof name, NULL, &size, &type, name);
            [list addObject:DPJObject(@"name", DPJCStr(name), @"size", DPJInt(size), @"type", DPJHex32(type), nil)];
        }
        for (GLint i = 0; i < attribs && i < 16; i++) {
            char name[64] = {0};
            GLint size = 0;
            GLenum type = 0;
            glGetActiveAttrib(p, (GLuint)i, sizeof name, NULL, &size, &type, name);
            [alist addObject:DPJObject(@"name", DPJCStr(name), @"location", DPJInt(glGetAttribLocation(p, name)), nil)];
        }
        more = DPJObject(@"uniforms", DPJArray(list), @"attributes", DPJArray(alist),
                         @"location.u", DPJInt(glGetUniformLocation(p, "u")),
                         @"location.u[0]", DPJInt(glGetUniformLocation(p, "u[0]")),
                         @"location.u[2]", DPJInt(glGetUniformLocation(p, "u[2]")),
                         @"location.u[3]", DPJInt(glGetUniformLocation(p, "u[3]")),
                         @"location.f", DPJInt(glGetUniformLocation(p, "f")), nil);
    }
    glDeleteProgram(p);
    glDeleteShader(vs);
    glDeleteShader(fs);
    return DPJObject(@"vertexCompiled", DPJInt(vsOK), @"compiled", DPJInt(fsOK), @"logEmpty", DPJBool(fsLog <= 1),
                     @"linked", DPJInt(linked), @"program", more, @"e", DPJHex32(glGetError()), nil);
}

DP_CASE(fw_gles_shaders, behaviour) {
    const struct {
        const char *name;
        const char *source;
        BOOL uniforms;
    } shaders[] = {
        {"plain", "precision mediump float;\nvarying vec2 v;\nvoid main() { gl_FragColor = vec4(v, 0.0, 1.0); }\n", YES},
        {"noDefaultPrecision", "varying vec2 v;\nvoid main() { gl_FragColor = vec4(v, 0.0, 1.0); }\n", NO},
        {"highp", "precision highp float;\nvarying vec2 v;\nvoid main() { gl_FragColor = vec4(v, 0.0, 1.0); }\n", NO},
        {"derivatives", "#extension GL_OES_standard_derivatives : enable\nprecision mediump float;\nvarying vec2 v;\n"
                        "void main() { gl_FragColor = vec4(dFdx(v), fwidth(v.x), 1.0); }\n", NO},
        {"derivativesUndeclared", "precision mediump float;\nvarying vec2 v;\nvoid main() { gl_FragColor = vec4(dFdx(v), 0.0, 1.0); }\n", NO},
        {"textureLod", "#extension GL_EXT_shader_texture_lod : enable\nprecision mediump float;\nuniform sampler2D s;\n"
                       "varying vec2 v;\nvoid main() { gl_FragColor = texture2DLodEXT(s, v, 0.0); }\n", NO},
        {"shadowSamplers", "#extension GL_EXT_shadow_samplers : enable\nprecision mediump float;\nuniform sampler2DShadow s;\n"
                           "varying vec2 v;\nvoid main() { gl_FragColor = vec4(shadow2DEXT(s, vec3(v, 0.5))); }\n", NO},
        {"framebufferFetch", "#extension GL_EXT_shader_framebuffer_fetch : require\nprecision mediump float;\n"
                             "void main() { gl_FragColor = gl_LastFragData[0] * 0.5; }\n", NO},
        {"syntaxError", "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0) }\n", NO},
        {"fragData", "precision mediump float;\nvoid main() { gl_FragData[0] = vec4(1.0); }\n", NO},
        {"loopNotConstant", "precision mediump float;\nuniform int n;\nvoid main() { float a = 0.0;\n"
                            "for (int i = 0; i < n; i++) a += 0.1;\ngl_FragColor = vec4(a); }\n", NO},
        {"version100", "#version 100\nprecision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n", NO},
        {"version300es", "#version 300 es\nprecision mediump float;\nout vec4 o;\nvoid main() { o = vec4(1.0); }\n", NO},
        {"intToFloat", "precision mediump float;\nvoid main() { float a = 1; gl_FragColor = vec4(a); }\n", NO},
        {"arrayUniform", "precision mediump float;\nuniform vec4 u[3];\nuniform float f;\nvarying vec2 v;\n"
                         "void main() { gl_FragColor = u[0] + u[2] * f + vec4(v, 0.0, 0.0); }\n", YES},
        {"unusedUniform", "precision mediump float;\nuniform vec4 u[3];\nvoid main() { gl_FragColor = vec4(1.0); }\n", YES},
    };
    EAGLContext *before = nil;
    if (!FWGLBegin(kEAGLRenderingAPIOpenGLES2, &before)) {
        [EAGLContext setCurrentContext:before];
        DPSkip(c, "fw.gles.shaders", "no ES 2.0 context");
        return;
    }
    for (size_t i = 0; i < sizeof shaders / sizeof shaders[0]; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.gles.shader.%s", shaders[i].name];
        const char *source = shaders[i].source;
        const BOOL uniforms = shaders[i].uniforms;
        FWTry(c, name.UTF8String, ^{ DPReport(c, name.UTF8String, YES, nil, shaderAnswer(source, uniforms)); });
    }
    // Attributes left to the linker: the locations it gives p and t when
    // nothing binds them.
    FWTry(c, "fw.gles.attributeLocations.unbound", ^{
        GLint ok = 0, log = 0;
        GLuint vs = FWGLShader(GL_VERTEX_SHADER,
                               "attribute vec4 a;\nattribute vec4 b;\nattribute vec2 t;\nvarying vec2 v;\n"
                               "void main() { v = t + b.xy; gl_Position = a; }\n",
                               &ok, &log);
        GLuint fs = FWGLShader(GL_FRAGMENT_SHADER, "precision mediump float;\nvarying vec2 v;\nvoid main() { gl_FragColor = vec4(v, 0.0, 1.0); }\n",
                               &ok, &log);
        GLuint p = glCreateProgram();
        glAttachShader(p, vs);
        glAttachShader(p, fs);
        glLinkProgram(p);
        DPReport(c, "fw.gles.attributeLocations.unbound", YES, nil,
                 DPJObject(@"a", DPJInt(glGetAttribLocation(p, "a")), @"b", DPJInt(glGetAttribLocation(p, "b")),
                           @"t", DPJInt(glGetAttribLocation(p, "t")), nil));
        glDeleteProgram(p);
        glDeleteShader(vs);
        glDeleteShader(fs);
    });
    FWGLEnd(before);
}
