// EXT_texture_storage (behaviour): the error each glTexStorage2DEXT raises,
// with sized and with compressed formats, of a 2D texture and of a cube map,
// what an immutable texture refuses afterwards, and whether a PVRTC level
// put into such storage with glCompressedTexSubImage2D draws as the same
// level uploaded with glCompressedTexImage2D. An engine that finds the
// extension in the list allocates every texture this way.
//
// Lines fw.gles.storage.<what>: the errors by step, each read right after
// its call.

#import "fw_gl.h"

typedef void (^FWStorageStep)(NSString *);

static void withErrors(DPCase *c, const char *name, void (^body)(FWStorageStep)) {
    FWTry(c, name, ^{
        EAGLContext *before = nil;
        if (!FWGLBegin(kEAGLRenderingAPIOpenGLES2, &before)) {
            [EAGLContext setCurrentContext:before];
            DPSkip(c, name, "no ES 2.0 context");
            return;
        }
        glGetError();
        NSMutableArray *out = [NSMutableArray array];
        body(^(NSString *what) {
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(what), DPJHex32(glGetError())]];
        });
        FWGLEnd(before);
        DPReport(c, name, YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });
}

static GLuint bound(GLenum target) {
    GLuint t = 0;
    glGenTextures(1, &t);
    glBindTexture(target, t);
    return t;
}

DP_CASE(fw_gles_storage, behaviour) {
    static const struct {
        const char *name;
        GLenum format;
    } formats[] = {
        {"rgba8", GL_RGBA8_OES},
        {"rgb565", GL_RGB565},
        {"unsized.rgba", GL_RGBA},
        {"pvrtc4.rgb", GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG},
        {"pvrtc4.rgba", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG},
        {"pvrtc2.rgb", GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG},
        {"pvrtc2.rgba", GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG},
        {"pvrtc4.srgb", 0x8A55},
        {"pvrtc4.srgba", 0x8A57},
        {"0x1234", 0x1234},
    };
    const size_t count = sizeof formats / sizeof formats[0];
    withErrors(c, "fw.gles.storage.formats", ^(FWStorageStep step) {
        for (size_t i = 0; i < count; i++) {
            GLuint t = bound(GL_TEXTURE_2D);
            glTexStorage2DEXT(GL_TEXTURE_2D, 1, formats[i].format, 32, 32);
            step([NSString stringWithFormat:@"%s", formats[i].name]);
            GLint immutable = -1;
            glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_IMMUTABLE_FORMAT_EXT, &immutable);
            step([NSString stringWithFormat:@"%s.immutable=%d", formats[i].name, immutable]);
            glDeleteTextures(1, &t);
        }
    });
    withErrors(c, "fw.gles.storage.shapes", ^(FWStorageStep step) {
        const struct {
            const char *name;
            GLenum format;
            GLsizei levels, w, h;
        } shapes[] = {
            {"rgba8.32x32.6levels", GL_RGBA8_OES, 6, 32, 32},
            {"rgba8.32x32.7levels", GL_RGBA8_OES, 7, 32, 32},
            {"rgba8.32x8.6levels", GL_RGBA8_OES, 6, 32, 8},
            {"rgba8.12x20.1level", GL_RGBA8_OES, 1, 12, 20},
            {"rgba8.12x20.5levels", GL_RGBA8_OES, 5, 12, 20},
            {"rgba8.0levels", GL_RGBA8_OES, 0, 32, 32},
            {"rgba8.0x32", GL_RGBA8_OES, 1, 0, 32},
            {"rgba8.8192x1", GL_RGBA8_OES, 1, 8192, 1},
            {"pvrtc4.32x32.6levels", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 6, 32, 32},
            {"pvrtc4.32x32.7levels", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 7, 32, 32},
            {"pvrtc4.32x16.6levels", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 6, 32, 16},
            {"pvrtc4.12x12.1level", GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG, 1, 12, 12},
        };
        for (size_t i = 0; i < sizeof shapes / sizeof shapes[0]; i++) {
            GLuint t = bound(GL_TEXTURE_2D);
            glTexStorage2DEXT(GL_TEXTURE_2D, shapes[i].levels, shapes[i].format, shapes[i].w, shapes[i].h);
            step([NSString stringWithFormat:@"%s", shapes[i].name]);
            glDeleteTextures(1, &t);
        }
    });
    withErrors(c, "fw.gles.storage.after", ^(FWStorageStep step) {
        static uint8_t bytes[32 * 32 * 4];
        glBindTexture(GL_TEXTURE_2D, 0);
        glTexStorage2DEXT(GL_TEXTURE_2D, 1, GL_RGBA8_OES, 8, 8);
        step(@"texture0");
        GLuint t = bound(GL_TEXTURE_2D);
        glTexStorage2DEXT(GL_TEXTURE_2D, 1, GL_RGBA8_OES, 32, 32);
        step(@"rgba8");
        glTexStorage2DEXT(GL_TEXTURE_2D, 1, GL_RGBA8_OES, 32, 32);
        step(@"rgba8.again");
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 32, 32, 0, GL_RGBA, GL_UNSIGNED_BYTE, bytes);
        step(@"rgba8.texImage");
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 32, 32, GL_RGBA, GL_UNSIGNED_BYTE, bytes);
        step(@"rgba8.texSubImage");
        glTexSubImage2D(GL_TEXTURE_2D, 1, 0, 0, 16, 16, GL_RGBA, GL_UNSIGNED_BYTE, bytes);
        step(@"rgba8.texSubImage.level1of1");
        glDeleteTextures(1, &t);
        t = bound(GL_TEXTURE_2D);
        const GLenum f = GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG;
        glTexStorage2DEXT(GL_TEXTURE_2D, 6, f, 32, 32);
        step(@"pvrtc4");
        for (int l = 0; l < 6; l++) {
            const GLsizei s = 32 >> l, m = MAX(s, 8);
            glCompressedTexSubImage2D(GL_TEXTURE_2D, l, 0, 0, s, s, f, m * m / 2, bytes);
            step([NSString stringWithFormat:@"pvrtc4.level%d", l]);
        }
        glCompressedTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 16, 16, f, 128, bytes);
        step(@"pvrtc4.part");
        glCompressedTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 32, 32, f, 511, bytes);
        step(@"pvrtc4.short");
        glCompressedTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 32, 32, GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG, 512, bytes);
        step(@"pvrtc4.otherFormat");
        glCompressedTexImage2D(GL_TEXTURE_2D, 0, f, 32, 32, 0, 512, bytes);
        step(@"pvrtc4.compressedTexImage");
        glDeleteTextures(1, &t);
        t = bound(GL_TEXTURE_CUBE_MAP);
        glTexStorage2DEXT(GL_TEXTURE_CUBE_MAP, 4, GL_RGBA8_OES, 8, 8);
        step(@"cube.rgba8");
        for (int i = 0; i < 6; i++) {
            glTexSubImage2D(GL_TEXTURE_CUBE_MAP_POSITIVE_X + (GLenum)i, 0, 0, 0, 8, 8, GL_RGBA, GL_UNSIGNED_BYTE, bytes);
            step([NSString stringWithFormat:@"cube.rgba8.face%d", i]);
        }
        glDeleteTextures(1, &t);
        t = bound(GL_TEXTURE_CUBE_MAP);
        glTexStorage2DEXT(GL_TEXTURE_CUBE_MAP, 1, GL_RGBA8_OES, 8, 4);
        step(@"cube.rgba8.8x4");
        glTexStorage2DEXT(GL_TEXTURE_CUBE_MAP_POSITIVE_X, 1, GL_RGBA8_OES, 8, 8);
        step(@"cube.face");
        glTexStorage2DEXT(GL_TEXTURE_CUBE_MAP, 1, f, 8, 8);
        step(@"cube.pvrtc4");
        glCompressedTexSubImage2D(GL_TEXTURE_CUBE_MAP_POSITIVE_Y, 0, 0, 0, 8, 8, f, 32, bytes);
        step(@"cube.pvrtc4.face");
        glDeleteTextures(1, &t);
    });
}

// A level put into storage is drawn as the one uploaded outright.
DP_CASE(fw_gles_storage_drawn, behaviour) {
    static const struct {
        const char *name;
        GLsizei w, h;
    } sizes[] = {{"16x16", 16, 16}, {"32x16", 32, 16}, {"8x32", 8, 32}};
    withErrors(c, "fw.gles.storage.drawn", ^(FWStorageStep step) {
        const GLuint program = FWGLProgram(FWGLTextureSource);
        glUseProgram(program);
        glUniform1i(glGetUniformLocation(program, "s"), 0);
        const GLenum f = GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG;
        for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; i++) {
            const GLsizei w = sizes[i].w, h = sizes[i].h;
            NSData *seen[2] = {nil, nil};
            for (int way = 0; way < 2; way++) {
                GLuint t = bound(GL_TEXTURE_2D);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST_MIPMAP_NEAREST);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                int levels = 1;
                while (MAX(w, h) >> levels) levels++;
                if (way) glTexStorage2DEXT(GL_TEXTURE_2D, levels, f, w, h);
                for (int l = 0; l < levels; l++) {
                    const GLsizei lw = MAX(w >> l, 1), lh = MAX(h >> l, 1);
                    NSMutableData *d = [NSMutableData dataWithLength:(NSUInteger)(MAX(lw, 8) * MAX(lh, 8) / 2)];
                    FWLCG(d.mutableBytes, d.length, (uint32_t)(50 + l));
                    if (way) glCompressedTexSubImage2D(GL_TEXTURE_2D, l, 0, 0, lw, lh, f, (GLsizei)d.length, d.bytes);
                    else glCompressedTexImage2D(GL_TEXTURE_2D, l, f, lw, lh, 0, (GLsizei)d.length, d.bytes);
                    step([NSString stringWithFormat:@"%s.%s.level%d", sizes[i].name, way ? "storage" : "image", l]);
                }
                NSMutableData *all = [NSMutableData data];
                for (int l = 0; l < 2; l++) {
                    FWFramebuffer fb = FWGLFramebuffer(w >> l, h >> l, NO);
                    glDisable(GL_BLEND);
                    glClear(GL_COLOR_BUFFER_BIT);
                    glBindTexture(GL_TEXTURE_2D, t);
                    FWGLQuad();
                    [all appendData:FWGLRead(w >> l, h >> l)];
                    FWGLFramebufferDelete(&fb);
                }
                seen[way] = all;
                step([NSString stringWithFormat:@"%s.%s.drawn", sizes[i].name, way ? "storage" : "image"]);
                glDeleteTextures(1, &t);
            }
            const NSUInteger first = (NSUInteger)(w * h * 4);
            for (int l = 0; l < 2; l++) {
                const NSRange level = l ? NSMakeRange(first, seen[0].length - first) : NSMakeRange(0, first);
                NSData *image = [seen[0] subdataWithRange:level], *storage = [seen[1] subdataWithRange:level];
                NSData *nothing = [NSMutableData dataWithLength:level.length];
                step([NSString stringWithFormat:@"%s.level%d.same=%d.imageBlank=%d.storageBlank=%d", sizes[i].name, l,
                                                [image isEqualToData:storage], [image isEqualToData:nothing],
                                                [storage isEqualToData:nothing]]);
            }
        }
    });
}
