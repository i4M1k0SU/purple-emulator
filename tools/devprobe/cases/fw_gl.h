// What the OpenGL ES cases (cases/fw_gles*.m) share: a context of the app's
// own made current and the one before put back, a framebuffer of a
// renderbuffer to draw into and read back, a program, and a quad that
// covers the viewport with texture coordinates from 0 to 1 -- so that a
// texture drawn at its own size with GL_NEAREST lands a texel a pixel, the
// first row read back being the texture's first.
//
// Nothing is shown: there is no layer and no drawable, only framebuffers of
// the app's own.

#pragma once

#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>

#import "fw_common.h"

// A context of `api`, made current: the one before is in *before, to be put
// back with FWGLEnd. nil where the system makes none of that API.
static inline EAGLContext *FWGLBegin(EAGLRenderingAPI api, EAGLContext **before) {
    *before = [EAGLContext currentContext];
    EAGLContext *cx = [[EAGLContext alloc] initWithAPI:api];
    if (cx && ![EAGLContext setCurrentContext:cx]) return nil;
    return cx;
}

static inline void FWGLEnd(EAGLContext *before) {
    glFinish();
    [EAGLContext setCurrentContext:before];
}

typedef struct {
    GLuint fbo, color, depth;
    GLenum status;
} FWFramebuffer;

// A framebuffer of an RGBA8 renderbuffer w x h (and a 24-bit depth buffer
// with `depth`), bound, its viewport the whole of it.
static inline FWFramebuffer FWGLFramebuffer(GLsizei w, GLsizei h, BOOL depth) {
    FWFramebuffer f = {0, 0, 0, 0};
    glGenFramebuffers(1, &f.fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, f.fbo);
    glGenRenderbuffers(1, &f.color);
    glBindRenderbuffer(GL_RENDERBUFFER, f.color);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8_OES, w, h);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, f.color);
    if (depth) {
        glGenRenderbuffers(1, &f.depth);
        glBindRenderbuffer(GL_RENDERBUFFER, f.depth);
        glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT24_OES, w, h);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, f.depth);
    }
    f.status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    glViewport(0, 0, w, h);
    return f;
}

static inline void FWGLFramebufferDelete(FWFramebuffer *f) {
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    if (f->color) glDeleteRenderbuffers(1, &f->color);
    if (f->depth) glDeleteRenderbuffers(1, &f->depth);
    if (f->fbo) glDeleteFramebuffers(1, &f->fbo);
    memset(f, 0, sizeof *f);
}

// The pixels of the bound framebuffer, RGBA, rows from the bottom.
static inline NSData *FWGLRead(GLsizei w, GLsizei h) {
    NSMutableData *d = [NSMutableData dataWithLength:(NSUInteger)(w * h * 4)];
    glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, d.mutableBytes);
    return d;
}

// A shader of `type`: its name, and whether it compiled and its log's length
// in *compiled and *logLength.
static inline GLuint FWGLShader(GLenum type, const char *source, GLint *compiled, GLint *logLength) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &source, NULL);
    glCompileShader(s);
    glGetShaderiv(s, GL_COMPILE_STATUS, compiled);
    glGetShaderiv(s, GL_INFO_LOG_LENGTH, logLength);
    return s;
}

// The vertex shader every program here is made with: a position in p and a
// texture coordinate in t, bound to 0 and 1.
static const char *const FWGLVertexSource =
    "attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\nvoid main() { v = t; gl_Position = p; }\n";

// A program of the vertex shader above and `fragment`, p bound to 0 and t to
// 1: 0 where it did not compile or link.
static inline GLuint FWGLProgram(const char *fragment) {
    GLint ok = 0, log = 0;
    GLuint vs = FWGLShader(GL_VERTEX_SHADER, FWGLVertexSource, &ok, &log);
    if (!ok) return 0;
    GLuint fs = FWGLShader(GL_FRAGMENT_SHADER, fragment, &ok, &log);
    if (!ok) return 0;
    GLuint p = glCreateProgram();
    glAttachShader(p, vs);
    glAttachShader(p, fs);
    glBindAttribLocation(p, 0, "p");
    glBindAttribLocation(p, 1, "t");
    glLinkProgram(p);
    glDeleteShader(vs);
    glDeleteShader(fs);
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        glDeleteProgram(p);
        return 0;
    }
    return p;
}

// Two triangles over the viewport, texture coordinates 0 to 1, from client
// memory.
static inline void FWGLQuad(void) {
    static const GLfloat pos[] = {-1, -1, 1, -1, -1, 1, 1, 1};
    static const GLfloat tex[] = {0, 0, 1, 0, 0, 1, 1, 1};
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, pos);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 0, tex);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glDisableVertexAttribArray(0);
    glDisableVertexAttribArray(1);
}

// The fragment shader that draws a texture as it is.
static const char *const FWGLTextureSource =
    "precision mediump float;\nuniform sampler2D s;\nvarying vec2 v;\nvoid main() { gl_FragColor = texture2D(s, v); }\n";

// A deterministic run of bytes: the LCG of the C standard's example.
static inline void FWLCG(uint8_t *out, size_t n, uint32_t seed) {
    for (size_t i = 0; i < n; i++) {
        seed = seed * 1103515245u + 12345u;
        out[i] = (uint8_t)(seed >> 16);
    }
}
