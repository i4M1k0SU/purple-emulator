// PVRTC decoded (device): textures of PVRTC data made by a fixed LCG -- 4 and
// 2 bits a pixel, RGB and RGBA, square at three sizes and not square --
// uploaded with glCompressedTexImage2D, drawn at their own size with
// GL_NEAREST into an RGBA8 framebuffer and read back. The SGX's decoder is
// the reference of the format, and most textures of the games of 2009 to
// 2012 were PVRTC; Purple Emulator hands a square one to Metal and decodes
// the others itself. An RGBA8 texture drawn the same way first says whether
// the drawing is exact, on which the rest depends.
//
// Each line has the upload's error and the pixels read back, rows from the
// texture's first, as hex (DPReportLarge). Lines fw.pvrtc.<what>.

#import "fw_gl.h"

static NSString *drawn(GLuint program, GLuint tex, GLsizei w, GLsizei h) {
    FWFramebuffer fb = FWGLFramebuffer(w, h, NO);
    glDisable(GL_BLEND);
    glDisable(GL_DITHER);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    glUseProgram(program);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, tex);
    glUniform1i(glGetUniformLocation(program, "s"), 0);
    FWGLQuad();
    NSData *px = FWGLRead(w, h);
    const GLenum status = fb.status;
    FWGLFramebufferDelete(&fb);
    return DPJObject(@"framebuffer", DPJHex32(status), @"pixels", DPJStr(DPHex(px.bytes, px.length)),
                     @"e", DPJHex32(glGetError()), nil);
}

static GLuint texture(void) {
    GLuint t = 0;
    glGenTextures(1, &t);
    glBindTexture(GL_TEXTURE_2D, t);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    return t;
}

DP_CASE(fw_pvrtc_decode, device) {
    EAGLContext *before = nil;
    if (!FWGLBegin(kEAGLRenderingAPIOpenGLES2, &before)) {
        [EAGLContext setCurrentContext:before];
        DPSkip(c, "fw.pvrtc", "no ES 2.0 context");
        return;
    }
    const GLuint program = FWGLProgram(FWGLTextureSource);
    if (!program) {
        FWGLEnd(before);
        DPReport(c, "fw.pvrtc.program", NO, nil, @"null");
        return;
    }
    FWTry(c, "fw.pvrtc.control.rgba8.16x16", ^{
        uint8_t px[16 * 16 * 4];
        FWLCG(px, sizeof px, 7);
        GLuint t = texture();
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE, px);
        const GLenum e = glGetError();
        FWFramebuffer fb = FWGLFramebuffer(16, 16, NO);
        glDisable(GL_BLEND);
        glDisable(GL_DITHER);
        glUseProgram(program);
        glBindTexture(GL_TEXTURE_2D, t);
        glUniform1i(glGetUniformLocation(program, "s"), 0);
        FWGLQuad();
        NSData *back = FWGLRead(16, 16);
        FWGLFramebufferDelete(&fb);
        glDeleteTextures(1, &t);
        const BOOL same = back.length == sizeof px && memcmp(back.bytes, px, sizeof px) == 0;
        DPReport(c, "fw.pvrtc.control.rgba8.16x16", same, nil,
                 DPJObject(@"upload", DPJHex32(e), @"exact", DPJBool(same),
                           @"pixels", same ? @"null" : DPJStr(DPHex(back.bytes, back.length)), nil));
    });
    const struct {
        const char *name;
        GLenum format;
        GLsizei w, h;
        int bpp;
    } textures[] = {
        {"4bpp.rgb.8x8", GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG, 8, 8, 4},
        {"4bpp.rgba.8x8", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 8, 8, 4},
        {"4bpp.rgb.16x16", GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG, 16, 16, 4},
        {"4bpp.rgba.16x16", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 16, 16, 4},
        {"4bpp.rgb.32x32", GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG, 32, 32, 4},
        {"4bpp.rgba.32x32", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 32, 32, 4},
        {"2bpp.rgb.16x16", GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG, 16, 16, 2},
        {"2bpp.rgba.16x16", GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG, 16, 16, 2},
        {"2bpp.rgb.32x32", GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG, 32, 32, 2},
        {"2bpp.rgba.32x32", GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG, 32, 32, 2},
        {"4bpp.rgba.16x8", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 16, 8, 4},
        {"4bpp.rgb.8x16", GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG, 8, 16, 4},
        {"2bpp.rgba.32x16", GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG, 32, 16, 2},
        {"2bpp.rgb.16x32", GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG, 16, 32, 2},
    };
    for (size_t i = 0; i < sizeof textures / sizeof textures[0]; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.pvrtc.%s", textures[i].name];
        const GLenum format = textures[i].format;
        const GLsizei w = textures[i].w, h = textures[i].h;
        const int bpp = textures[i].bpp;
        // A decoder that dies on one texture loses that texture alone.
        if (!DPStep(c, name.UTF8String)) continue;
        FWTry(c, name.UTF8String, ^{
            const GLsizei size = bpp == 4 ? MAX(w, 8) * MAX(h, 8) * 4 / 8 : MAX(w, 16) * MAX(h, 8) * 2 / 8;
            NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)size];
            FWLCG(data.mutableBytes, data.length, (uint32_t)(1000 + i));
            GLuint t = texture();
            glGetError();
            glCompressedTexImage2D(GL_TEXTURE_2D, 0, format, w, h, 0, size, data.bytes);
            const GLenum e = glGetError();
            NSString *pixels = drawn(program, t, w, h);
            glGenerateMipmap(GL_TEXTURE_2D);
            const GLenum mip = glGetError();
            glDeleteTextures(1, &t);
            DPReportLarge(c, name.UTF8String, e == GL_NO_ERROR, nil,
                          DPJObject(@"imageSize", DPJInt(size), @"upload", DPJHex32(e), @"drawn", pixels,
                                    @"generateMipmap", DPJHex32(mip), nil));
        });
    }
    glDeleteProgram(program);
    FWGLEnd(before);
}
