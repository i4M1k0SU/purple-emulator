// The GPU's drawing in detail (device): which pixels a triangle covers when
// its edge runs through their centres, what mediump keeps of a number, the
// weights of bilinear filtering, what glGenerateMipmap makes of a 4x4
// texture, and how a colour, a clear and a blend are rounded to a byte. Each
// GPU answers these its own way, and Metal under Purple Emulator cannot be
// made to answer them bit for bit as the SGX543 did: they say how far apart
// the two are, not what to copy.
//
// Pixels are read back from an RGBA8 framebuffer, rows from the bottom.
// Lines fw.gldraw.<what>.

#import "fw_gl.h"

static const char *const colorSource =
    "precision mediump float;\nuniform vec4 color;\nvoid main() { gl_FragColor = color; }\n";

// Triangles in pixel coordinates of an 8x8 framebuffer, white over black,
// the red byte of each pixel said.
static NSString *coverage(GLuint program, const GLfloat *pixelsXY, int vertices, BOOL additive) {
    FWFramebuffer fb = FWGLFramebuffer(8, 8, NO);
    glDisable(GL_DITHER);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    if (additive) {
        glEnable(GL_BLEND);
        glBlendFunc(GL_ONE, GL_ONE);
    } else {
        glDisable(GL_BLEND);
    }
    glUseProgram(program);
    glUniform4f(glGetUniformLocation(program, "color"), additive ? 0.5f : 1, 0, 0, 1);
    GLfloat ndc[32];
    for (int i = 0; i < vertices * 2; i++) ndc[i] = pixelsXY[i] / 4.0f - 1.0f;
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, ndc);
    glDrawArrays(GL_TRIANGLES, 0, vertices);
    glDisableVertexAttribArray(0);
    glDisable(GL_BLEND);
    NSData *px = FWGLRead(8, 8);
    FWGLFramebufferDelete(&fb);
    uint8_t red[64];
    for (int i = 0; i < 64; i++) red[i] = ((const uint8_t *)px.bytes)[i * 4];
    return DPJStr(DPHex(red, sizeof red));
}

DP_CASE(fw_gles_rasterization, device) {
    EAGLContext *before = nil;
    if (!FWGLBegin(kEAGLRenderingAPIOpenGLES2, &before)) {
        [EAGLContext setCurrentContext:before];
        DPSkip(c, "fw.gldraw", "no ES 2.0 context");
        return;
    }
    const GLuint program = FWGLProgram(colorSource);
    FWTry(c, "fw.gldraw.coverage", ^{
        if (!program) {
            DPReport(c, "fw.gldraw.coverage", NO, nil, @"null");
            return;
        }
        // The diagonal of the first runs through the centres of the pixels
        // on it; the second's corners are pixel centres; the third and the
        // fourth are a quad's two halves drawn adding, so that a pixel both
        // cover is brighter and one neither covers is black.
        static const GLfloat edges[] = {0, 0, 8, 0, 0, 8};
        static const GLfloat centres[] = {0.5f, 0.5f, 7.5f, 0.5f, 0.5f, 7.5f};
        static const GLfloat quad[] = {0, 0, 8, 0, 0, 8, 8, 0, 8, 8, 0, 8};
        static const GLfloat thin[] = {0, 3.5f, 8, 3.5f, 0, 4.5f, 8, 3.5f, 8, 4.5f, 0, 4.5f};
        DPReport(c, "fw.gldraw.coverage", YES, nil,
                 DPJObject(@"edgeThroughCentres", coverage(program, edges, 3, NO),
                           @"cornersAtCentres", coverage(program, centres, 3, NO),
                           @"quadHalvesAdded", coverage(program, quad, 6, YES),
                           @"oneRowBetweenCentres", coverage(program, thin, 6, NO), @"e", DPJHex32(glGetError()), nil));
    });
    if (program) glDeleteProgram(program);

    // What each precision keeps of u = 0.1234567: fract(u * 2^n) for n of
    // 10, 12 and 16, and u itself, each as a byte.
    FWTry(c, "fw.gldraw.precision", ^{
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *precision in @[ @"lowp", @"mediump", @"highp" ]) {
            NSString *fs = [NSString stringWithFormat:@"precision %@ float;\nuniform float u;\nvoid main() { gl_FragColor = "
                                                      @"vec4(fract(u * 1024.0), fract(u * 4096.0), fract(u * 65536.0), u); }\n",
                                                      precision];
            const GLuint p = FWGLProgram(fs.UTF8String);
            if (!p) {
                [out addObject:[NSString stringWithFormat:@"%@:null", DPJStr(precision)]];
                continue;
            }
            FWFramebuffer fb = FWGLFramebuffer(1, 1, NO);
            glDisable(GL_DITHER);
            glDisable(GL_BLEND);
            glUseProgram(p);
            glUniform1f(glGetUniformLocation(p, "u"), 0.1234567f);
            FWGLQuad();
            NSData *px = FWGLRead(1, 1);
            FWGLFramebufferDelete(&fb);
            glDeleteProgram(p);
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(precision), DPJStr(DPHex(px.bytes, px.length))]];
        }
        DPReport(c, "fw.gldraw.precision", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });

    const GLuint textured = FWGLProgram(FWGLTextureSource);
    // Bilinear: a black and a white texel drawn 16 wide; a 2x2 of four greys
    // drawn 8x8.
    FWTry(c, "fw.gldraw.bilinear", ^{
        if (!textured) {
            DPReport(c, "fw.gldraw.bilinear", NO, nil, @"null");
            return;
        }
        NSMutableArray *out = [NSMutableArray array];
        const struct {
            const char *name;
            GLsizei tw, th, w, h;
            uint8_t texels[16];
        } cases[] = {{"2x1to16x1", 2, 1, 16, 1, {0, 0, 0, 255, 255, 255, 255, 255}},
                     {"2x2to8x8", 2, 2, 8, 8, {0, 0, 0, 255, 85, 85, 85, 255, 170, 170, 170, 255, 255, 255, 255, 255}}};
        for (int i = 0; i < 2; i++) {
            GLuint t = 0;
            glGenTextures(1, &t);
            glBindTexture(GL_TEXTURE_2D, t);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, cases[i].tw, cases[i].th, 0, GL_RGBA, GL_UNSIGNED_BYTE, cases[i].texels);
            FWFramebuffer fb = FWGLFramebuffer(cases[i].w, cases[i].h, NO);
            glDisable(GL_DITHER);
            glDisable(GL_BLEND);
            glUseProgram(textured);
            glUniform1i(glGetUniformLocation(textured, "s"), 0);
            FWGLQuad();
            NSData *px = FWGLRead(cases[i].w, cases[i].h);
            FWGLFramebufferDelete(&fb);
            glDeleteTextures(1, &t);
            NSMutableData *red = [NSMutableData dataWithLength:px.length / 4];
            for (NSUInteger k = 0; k < red.length; k++) ((uint8_t *)red.mutableBytes)[k] = ((const uint8_t *)px.bytes)[k * 4];
            [out addObject:[NSString stringWithFormat:@"\"%s\":%@", cases[i].name, DPJStr(DPHex(red.bytes, red.length))]];
        }
        DPReport(c, "fw.gldraw.bilinear", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });
    // glGenerateMipmap of a 4x4 of sixteen colours: level 1 drawn into 2x2
    // and level 2 into 1x1, NEAREST_MIPMAP_NEAREST.
    FWTry(c, "fw.gldraw.generateMipmap", ^{
        if (!textured) {
            DPReport(c, "fw.gldraw.generateMipmap", NO, nil, @"null");
            return;
        }
        uint8_t texels[4 * 4 * 4];
        FWLCG(texels, sizeof texels, 99);
        for (int i = 0; i < 16; i++) texels[i * 4 + 3] = 255;
        GLuint t = 0;
        glGenTextures(1, &t);
        glBindTexture(GL_TEXTURE_2D, t);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, texels);
        glGenerateMipmap(GL_TEXTURE_2D);
        const GLenum e = glGetError();
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST_MIPMAP_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        NSMutableArray *levels = [NSMutableArray array];
        for (GLsizei size = 2; size >= 1; size /= 2) {
            FWFramebuffer fb = FWGLFramebuffer(size, size, NO);
            glDisable(GL_DITHER);
            glDisable(GL_BLEND);
            glUseProgram(textured);
            glUniform1i(glGetUniformLocation(textured, "s"), 0);
            FWGLQuad();
            NSData *px = FWGLRead(size, size);
            FWGLFramebufferDelete(&fb);
            [levels addObject:DPJStr(DPHex(px.bytes, px.length))];
        }
        glDeleteTextures(1, &t);
        DPReport(c, "fw.gldraw.generateMipmap", e == GL_NO_ERROR, nil,
                 DPJObject(@"e", DPJHex32(e), @"texels", DPJStr(DPHex(texels, sizeof texels)), @"level1", levels[0],
                           @"level2", levels[1], nil));
    });
    if (textured) glDeleteProgram(textured);

    // A colour to a byte: eight values written by a shader, one a pixel; a
    // clear; and a blend over white and over grey, with dithering on (the
    // default) and off.
    FWTry(c, "fw.gldraw.rounding", ^{
        const GLuint p = FWGLProgram(colorSource);
        if (!p) {
            DPReport(c, "fw.gldraw.rounding", NO, nil, @"null");
            return;
        }
        const GLfloat values[8] = {0.5f, 0.25f, 0.1f, 0.9f, 1.0f / 3, 2.0f / 3, 0.501f, 0.499f};
        NSMutableArray *out = [NSMutableArray array];
        for (int dither = 1; dither >= 0; dither--) {
            FWFramebuffer fb = FWGLFramebuffer(8, 1, NO);
            if (dither) glEnable(GL_DITHER);
            else glDisable(GL_DITHER);
            glDisable(GL_BLEND);
            glEnable(GL_SCISSOR_TEST);
            glUseProgram(p);
            for (int i = 0; i < 8; i++) {
                glScissor(i, 0, 1, 1);
                glUniform4f(glGetUniformLocation(p, "color"), values[i], values[i], values[i], values[i]);
                FWGLQuad();
            }
            NSData *written = FWGLRead(8, 1);
            glScissor(0, 0, 8, 1);
            glClearColor(0.5f, 0.2f, 0.4f, 0.6f);
            glClear(GL_COLOR_BUFFER_BIT);
            NSData *cleared = FWGLRead(1, 1);
            glClearColor(1, 1, 1, 1);
            glClear(GL_COLOR_BUFFER_BIT);
            glScissor(4, 0, 4, 1);
            glClearColor(0.5f, 0.5f, 0.5f, 1);
            glClear(GL_COLOR_BUFFER_BIT);
            glScissor(0, 0, 8, 1);
            glEnable(GL_BLEND);
            glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
            glUniform4f(glGetUniformLocation(p, "color"), 0.2f, 0.4f, 0.6f, 0.3f);
            FWGLQuad();
            NSData *blended = FWGLRead(8, 1);
            glDisable(GL_BLEND);
            glDisable(GL_SCISSOR_TEST);
            FWGLFramebufferDelete(&fb);
            [out addObject:[NSString stringWithFormat:@"\"%@\":%@", dither ? @"dither" : @"noDither",
                                                      DPJObject(@"written", DPJStr(DPHex(written.bytes, written.length)),
                                                                @"cleared", DPJStr(DPHex(cleared.bytes, cleared.length)),
                                                                @"blendedOverWhiteThenGrey",
                                                                DPJStr(DPHex(blended.bytes, blended.length)), nil)]];
        }
        glDeleteProgram(p);
        DPReport(c, "fw.gldraw.rounding", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });
    glEnable(GL_DITHER);
    FWGLEnd(before);
}
