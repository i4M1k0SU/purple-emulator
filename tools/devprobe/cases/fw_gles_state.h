// OpenGL ES's own state: which values the calls that set it take, what each of
// the glGets says of it, and what ES 1.1's texture environment draws. The lines
// of fw_gles_state.m, in OpenGL ES's own calls and Foundation.
//
// A file of its own because two things run it: devprobe, against a device's
// driver or the emulator's, and tools/metal_gl_check.mm, against the bridge and
// the renderer on a Mac's GPU, whose answers tests/checks/graphics.py holds to
// the ones an iPhone 5 gave (tests/data/device_gles_state_iphone5_ios9.txt).
// Each names what it calls GL(Name), which is glName on the first and the
// bridge's call of it on the second, with the arguments glName declares; an
// array handed over is thirty-two bytes at the least, which is what the second
// copies. It makes no context: a new one of the API it is told, 1 or 2, is
// current.

#pragma once

#import <Foundation/Foundation.h>
#include <math.h>

// ES 1.1's own, which the ES 2.0 headers do not have.
#ifdef __cplusplus
extern "C" {
#endif
void glAlphaFunc(GLenum func, GLfloat ref);
void glLogicOp(GLenum opcode);
void glShadeModel(GLenum mode);
void glMatrixMode(GLenum mode);
void glFogf(GLenum pname, GLfloat param);
void glTexEnvi(GLenum target, GLenum pname, GLint param);
void glPointSize(GLfloat size);
void glBlendEquationOES(GLenum mode);
void glGetTexEnviv(GLenum env, GLenum pname, GLint *params);
void glColor4f(GLfloat r, GLfloat g, GLfloat b, GLfloat a);
void glNormal3f(GLfloat x, GLfloat y, GLfloat z);
void glMultiTexCoord4f(GLenum unit, GLfloat s, GLfloat t, GLfloat r, GLfloat q);
void glPointParameterf(GLenum pname, GLfloat v);
void glPointParameterfv(GLenum pname, const GLfloat *v);
void glLightModelf(GLenum pname, GLfloat v);
void glLightModelfv(GLenum pname, const GLfloat *v);
void glFogfv(GLenum pname, const GLfloat *v);
void glPushMatrix(void);
void glPopMatrix(void);
void glClientActiveTexture(GLenum unit);
void glTexEnvfv(GLenum env, GLenum pname, const GLfloat *params);
void glGetTexEnvfv(GLenum env, GLenum pname, GLfloat *params);
void glLightf(GLenum light, GLenum pname, GLfloat v);
void glMaterialf(GLenum face, GLenum pname, GLfloat v);
void glTexEnvfv(GLenum target, GLenum pname, const GLfloat *params);
void glEnableClientState(GLenum array);
void glVertexPointer(GLint size, GLenum type, GLsizei stride, const GLvoid *pointer);
void glTexCoordPointer(GLint size, GLenum type, GLsizei stride, const GLvoid *pointer);
void glColorPointer(GLint size, GLenum type, GLsizei stride, const GLvoid *pointer);
void glNormalPointer(GLenum type, GLsizei stride, const GLvoid *pointer);
void glDisableClientState(GLenum array);
void glLightfv(GLenum light, GLenum pname, const GLfloat *v);
void glMaterialfv(GLenum face, GLenum pname, const GLfloat *v);
void glTranslatef(GLfloat x, GLfloat y, GLfloat z);
void glLoadIdentity(void);
void glScalef(GLfloat x, GLfloat y, GLfloat z);
void *glMapBufferOES(GLenum target, GLenum access);
GLboolean glUnmapBufferOES(GLenum target);
#ifdef __cplusplus
}
#endif

typedef void (^FWGLSay)(NSString *name, NSString *line);

// A framebuffer to set the state of, and to draw into: RGBA8, and a depth
// buffer of 24 bits without a stencil.
static void FWGLStateTarget(GLsizei side) {
    GLuint names[3] = {0, 0, 0};
    GL(GenFramebuffers)(1, names);
    GL(BindFramebuffer)(GL_FRAMEBUFFER, names[0]);
    GL(GenRenderbuffers)(2, names + 1);
    GL(BindRenderbuffer)(GL_RENDERBUFFER, names[1]);
    GL(RenderbufferStorage)(GL_RENDERBUFFER, GL_RGBA8_OES, side, side);
    GL(FramebufferRenderbuffer)(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, names[1]);
    GL(BindRenderbuffer)(GL_RENDERBUFFER, names[2]);
    GL(RenderbufferStorage)(GL_RENDERBUFFER, GL_DEPTH_COMPONENT24_OES, side, side);
    GL(FramebufferRenderbuffer)(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, names[2]);
    GL(Viewport)(0, 0, side, side);
    GL(GetError)();
}

// ---- what is taken
//
// Each call is given a value it knows, then the one asked about, and is read
// back: "takes" the values it took, in hexadecimal as the headers have them,
// then the others by their error, and "else" a value taken that reads back as
// another, or one refused that changed what was there. A game of the era passed
// glBlendFunc whatever stood in a record it had not filled, and drew as if it
// had said nothing.

typedef void (^EnumCall)(GLint value);
typedef GLint (^EnumRead)(void);

static GLint enumGet(GLenum name) {
    GLint v = -1;
    GL(GetIntegerv)(name, &v);
    GL(GetError)();
    return v;
}

static void askEnum(FWGLSay say, NSString *name, GLint known, const GLint *values, int count, EnumCall call, EnumRead read) {
    NSMutableString *takes = [NSMutableString stringWithString:@"takes"], *other = [NSMutableString string];
    NSMutableDictionary *refused = [NSMutableDictionary dictionary];
    for (int i = 0; i < count; i++) {
        call(known);
        GL(GetError)();
        const GLint v = values[i];
        call(v);
        const GLenum e = GL(GetError)();
        const GLint now = read ? read() : e ? known : v;
        if (!e) {
            [takes appendFormat:@" %x", v];
        } else {
            NSString *key = [NSString stringWithFormat:@"%x", e];
            NSString *had = refused[key];
            refused[key] = [NSString stringWithFormat:@"%@ %x", had ? had : [key stringByAppendingString:@":"], v];
        }
        if (now != (e ? known : v)) [other appendFormat:@"%@%x reads %x", other.length ? @", " : @"; else ", v, now];
    }
    for (NSString *key in [refused.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [takes appendFormat:@"; %@", refused[key]];
    say(name, [takes stringByAppendingString:other]);
}

#define ASK(what, known, values, call, read)                                                                          \
    askEnum(say, [api stringByAppendingString:@"." what], known, values, (int)(sizeof values / sizeof *values),       \
            ^(GLint v) { call; }, read)
#define STATE(name) ^{ return enumGet(name); }

static void FWGLSettings(int which, FWGLSay say) {
    NSString *const api = which == 1 ? @"ES1" : @"ES2";
    static const GLint factors[] = {0, 1, 2, 0x300, 0x301, 0x302, 0x303, 0x304, 0x305, 0x306, 0x307, 0x308, 0x309,
                                    0x8001, 0x8002, 0x8003, 0x8004, 0x89e, 0x9368, -1};
    static const GLint equations[] = {0, 0x8005, 0x8006, 0x8007, 0x8008, 0x800a, 0x800b, 0x800c, 0x9368};
    static const GLint tests[] = {0, 0x1ff, 0x200, 0x201, 0x202, 0x203, 0x204, 0x205, 0x206, 0x207, 0x208, 0x9368};
    static const GLint faces[] = {0, 1, 0x403, 0x404, 0x405, 0x406, 0x408, 0x409, 0x9368};
    static const GLint ways[] = {0, 0x8ff, 0x900, 0x901, 0x902, 0x9368};
    static const GLint ops[] = {0, 1, 0x1500, 0x150a, 0x1dff, 0x1e00, 0x1e01, 0x1e02, 0x1e03, 0x8507, 0x8508, 0x9368};
    static const GLint logic[] = {0, 0x14ff, 0x1500, 0x1503, 0x150a, 0x150f, 0x1510, 0x9368};
    static const GLint shades[] = {0, 0x1cff, 0x1d00, 0x1d01, 0x1d02, 0x9368};
    static const GLint matrices[] = {0, 0x16ff, 0x1700, 0x1701, 0x1702, 0x1800, 0x9368};
    static const GLint fogs[] = {0, 1, 0x800, 0x801, 0x2600, 0x2601, 0x9368};
    static const GLint envs[] = {0, 0x104, 0xbe2, 0x1e01, 0x2100, 0x2101, 0x8570, 0x9368};
    static const GLint bits[] = {0, 1, 0x100, 0x200, 0x400, 0x4000, 0x4500, 0x8000, 0x4001};
    static const GLint sizes[] = {-1, 0, 1, 100000};
    static const GLint combines[] = {0, 0x104, 0xbe2, 0x1e01, 0x2100, 0x2101, 0x84e7, 0x8574, 0x8575, 0x86ae, 0x86af,
                                     0x9368};
    static const GLint sources[] = {0, 0x1702, 0x8575, 0x8576, 0x8577, 0x8578, 0x8579, 0x84c0, 0x84c1, 0x84c2, 0x9368};
    static const GLint operands[] = {0, 0x2ff, 0x300, 0x301, 0x302, 0x303, 0x304, 0x9368};
    static const GLint scales[] = {-1, 0, 1, 2, 3, 4, 5, 8};
    static const GLint angles[] = {-1, 0, 90, 91, 128, 129, 180, 181};
    // One of each call's own, others', and none.
    static const GLint names[] = {0, 0x404, 0x405, 0x408, 0xb52, 0xb53, 0xb61, 0xb62, 0xb63, 0xb64, 0xb66, 0xb67, 0x1200,
                                  0x1205, 0x1206, 0x1207, 0x1208, 0x1209, 0x1601, 0x2200, 0x2300, 0x4000, 0x4007, 0x4008, 0x8126,
                                  0x8127, 0x8128, 0x8129, 0x8500, 0x8571, 0x8861, 0x9368};
    static const GLint hints[] = {0, 0xc50, 0xc51, 0xc52, 0xc53, 0xc54, 0x8192, 0x8b8b, 0x9368};
    static const GLint modes[] = {0, 0x10ff, 0x1100, 0x1101, 0x1102, 0x1103, 0x9368};
    // The factor the other side of the same call, too: 303 where it stood.
    ASK("blendFunc.source", 0x302, factors, GL(BlendFunc)(v, 0x303), STATE(which == 1 ? 0xbe1 : 0x80c9));
    ASK("blendFunc.destination", 0x303, factors, GL(BlendFunc)(0x302, v), STATE(which == 1 ? 0xbe0 : 0x80c8));
    GL(BlendFunc)(0x302, 0x303);
    GL(GetError)();
    GL(BlendFunc)(1, 0x9368);
    GL(GetError)();
    say([api stringByAppendingString:@".blendFunc.one-good"],
        [NSString stringWithFormat:@"%x %x", enumGet(which == 1 ? 0xbe1 : 0x80c9), enumGet(which == 1 ? 0xbe0 : 0x80c8)]);
    ASK("depthFunc", 0x203, tests, GL(DepthFunc)(v), STATE(0xb74));
    ASK("cullFace", 0x405, faces, GL(CullFace)(v), STATE(0xb45));
    ASK("frontFace", 0x901, ways, GL(FrontFace)(v), STATE(0xb46));
    ASK("stencilFunc", 0x203, tests, GL(StencilFunc)(v, 1, 255), STATE(0xb92));
    ASK("stencilOp.fail", 0x1e00, ops, GL(StencilOp)(v, 0x1e00, 0x1e00), STATE(0xb94));
    ASK("stencilOp.zfail", 0x1e00, ops, GL(StencilOp)(0x1e00, v, 0x1e00), STATE(0xb95));
    ASK("stencilOp.zpass", 0x1e00, ops, GL(StencilOp)(0x1e00, 0x1e00, v), STATE(0xb96));
    GL(StencilFunc)(0x207, 0, 255);
    GL(StencilOp)(0x1e00, 0x1e00, 0x1e00);
    ASK("clear", 0, bits, GL(Clear)(v), nil);
    ASK("lineWidth", 1, sizes, GL(LineWidth)(v), STATE(0xb21));
    ASK("viewport", 16, sizes, GL(Viewport)(0, 0, v, 16), nil);
    ASK("scissor", 16, sizes, GL(Scissor)(0, 0, v, 16), nil);
    ASK("hint.target", 0x8192, hints, GL(Hint)(v, 0x1100), nil);
    ASK("hint.mode", 0x1100, modes, GL(Hint)(0x8192, v), STATE(0x8192));
    if (which == 1) {
        ASK("blendEquationOES", 0x8006, equations, GL(BlendEquationOES)(v), STATE(0x8009));
        ASK("alphaFunc", 0x207, tests, GL(AlphaFunc)(v, 0.5f), STATE(0xbc1));
        ASK("logicOp", 0x1503, logic, GL(LogicOp)(v), STATE(0xbf0));
        ASK("shadeModel", 0x1d01, shades, GL(ShadeModel)(v), STATE(0xb54));
        ASK("matrixMode", 0x1700, matrices, GL(MatrixMode)(v), STATE(0xba0));
        ASK("fogMode", 0x800, fogs, GL(Fogf)(0xb65, v), STATE(0xb65));
        ASK("texEnvMode", 0x2100, envs, GL(TexEnvi)(0x2300, 0x2200, v), ^{
            GLint now = -1;
            GL(GetTexEnviv)(0x2300, 0x2200, &now);
            GL(GetError)();
            return now;
        });
        ASK("pointSize", 1, sizes, GL(PointSize)(v), STATE(0xb11));
#define ENVIRONMENT(name) ^{ GLint now = -1; GL(GetTexEnviv)(0x2300, name, &now); GL(GetError)(); return now; }
        ASK("texEnv.combineColour", 0x2100, combines, GL(TexEnvi)(0x2300, 0x8571, v), ENVIRONMENT(0x8571));
        ASK("texEnv.combineAlpha", 0x2100, combines, GL(TexEnvi)(0x2300, 0x8572, v), ENVIRONMENT(0x8572));
        ASK("texEnv.sourceColour", 0x1702, sources, GL(TexEnvi)(0x2300, 0x8580, v), ENVIRONMENT(0x8580));
        ASK("texEnv.sourceAlpha", 0x1702, sources, GL(TexEnvi)(0x2300, 0x8588, v), ENVIRONMENT(0x8588));
        ASK("texEnv.operandColour", 0x302, operands, GL(TexEnvi)(0x2300, 0x8590, v), ENVIRONMENT(0x8590));
        ASK("texEnv.operandAlpha", 0x302, operands, GL(TexEnvi)(0x2300, 0x8598, v), ENVIRONMENT(0x8598));
        ASK("texEnv.scaleColour", 1, scales, GL(TexEnvi)(0x2300, 0x8573, v), ENVIRONMENT(0x8573));
        ASK("texEnv.scaleAlpha", 1, scales, GL(TexEnvi)(0x2300, 0xd1c, v), ENVIRONMENT(0xd1c));
        ASK("texEnv.name", 0x2200, names, GL(TexEnvi)(0x2300, v, 0x2100), nil);
        ASK("texEnv.target", 0x2300, names, GL(TexEnvi)(v, 0x2200, 0x2100), nil);
        ASK("fog.name", 0xb62, names, GL(Fogf)(v, 1), nil);
        ASK("fog.density", 1, sizes, GL(Fogf)(0xb62, v), STATE(0xb62));
        ASK("pointParameter.name", 0x8126, names, GL(PointParameterf)(v, 1), nil);
        ASK("pointParameter.least", 1, sizes, GL(PointParameterf)(0x8126, v), STATE(0x8126));
        ASK("pointParameter.most", 1, sizes, GL(PointParameterf)(0x8127, v), STATE(0x8127));
        ASK("pointParameter.fade", 1, sizes, GL(PointParameterf)(0x8128, v), STATE(0x8128));
        ASK("lightModel.name", 0xb52, names, GL(LightModelf)(v, 0), nil);
        ASK("light.which", 0x4000, names, GL(Lightf)(v, 0x1207, 1), nil);
        ASK("light.name", 0x1207, names, GL(Lightf)(0x4000, v, 1), nil);
        ASK("light.exponent", 1, sizes, GL(Lightf)(0x4000, 0x1205, v), nil);
        ASK("light.cutoff", 90, angles, GL(Lightf)(0x4000, 0x1206, v), nil);
        ASK("light.attenuation", 1, sizes, GL(Lightf)(0x4000, 0x1207, v), nil);
        ASK("material.face", 0x408, names, GL(Materialf)(v, 0x1601, 1), nil);
        ASK("material.name", 0x1601, names, GL(Materialf)(0x408, v, 1), nil);
        ASK("material.shininess", 1, angles, GL(Materialf)(0x408, 0x1601, v), nil);
    } else {
        ASK("blendEquation", 0x8006, equations, GL(BlendEquation)(v), STATE(0x8009));
        ASK("blendEquationSeparate.alpha", 0x8006, equations, GL(BlendEquationSeparate)(0x8006, v), STATE(0x883d));
        ASK("blendFuncSeparate.sourceAlpha", 0x302, factors, GL(BlendFuncSeparate)(1, 1, v, 1), STATE(0x80cb));
        ASK("blendFuncSeparate.destinationAlpha", 0x303, factors, GL(BlendFuncSeparate)(1, 1, 1, v), STATE(0x80ca));
        ASK("stencilFuncSeparate.face", 0x408, faces, GL(StencilFuncSeparate)(v, 0x207, 0, 255), nil);
        ASK("stencilOpSeparate.face", 0x408, faces, GL(StencilOpSeparate)(v, 0x1e00, 0x1e00, 0x1e00), nil);
        ASK("stencilMaskSeparate.face", 0x408, faces, GL(StencilMaskSeparate)(v, 255), nil);
    }
}

// ---- what is kept
//
// What glGetFloatv, glGetIntegerv and glGetBooleanv say of a state after the
// app has set it, which is how a library that draws for an app puts back what
// it changed.

static NSString *keptAs(GLenum pname, int count) {
    GLfloat f[16];
    GLint n[16];
    for (int i = 0; i < 16; i++) f[i] = -77, n[i] = -77;
    GL(GetError)();
    GL(GetFloatv)(pname, f);
    const GLenum e = GL(GetError)();
    GL(GetIntegerv)(pname, n);
    const GLenum e2 = GL(GetError)();
    GLboolean b[16];
    memset(b, 7, sizeof b);
    GL(GetBooleanv)(pname, b);
    const GLenum e3 = GL(GetError)();
    NSMutableString *out = [NSMutableString string];
    if (e) [out appendFormat:@"error %x", e];
    else for (int i = 0; i < count; i++) [out appendFormat:@"%@%g", i ? @" " : @"", f[i]];
    [out appendString:@" | "];
    if (e2) [out appendFormat:@"error %x", e2];
    else for (int i = 0; i < count; i++) [out appendFormat:@"%@%d", i ? @" " : @"", n[i]];
    [out appendString:@" | "];
    if (e3) [out appendFormat:@"error %x", e3];
    else for (int i = 0; i < count; i++) [out appendFormat:@"%@%d", i ? @" " : @"", b[i]];
    if (f[count] != -77 || n[count] != -77 || b[count] != 7) [out appendString:@" and more"];
    return out;
}

#define KEPT(what, pname, count, ...)                                                                                 \
    do {                                                                                                              \
        __VA_ARGS__;                                                                                                  \
        const GLenum set = GL(GetError)();                                                                            \
        NSString *const says = keptAs(pname, count);                                                                  \
        say([api stringByAppendingString:@"." what],                                                                  \
            set ? [NSString stringWithFormat:@"set: error %x; %@", set, says] : says);                                \
    } while (0)

static void FWGLKept(int which, FWGLSay say) {
    NSString *const api = which == 1 ? @"ES1" : @"ES2";
    KEPT("lineWidth.first", 0xb21, 1, );
    KEPT("lineWidth", 0xb21, 1, GL(LineWidth)(3.5f));
    KEPT("cullFace.first", 0xb45, 1, );
    KEPT("polygonOffset.factor", 0x8038, 1, GL(PolygonOffset)(1.5f, -2.5f));
    KEPT("polygonOffset.units", 0x2a00, 1, );
    KEPT("sampleCoverage.value", 0x80aa, 1, GL(SampleCoverage)(0.25f, 1));
    KEPT("sampleCoverage.invert", 0x80ab, 1, );
    KEPT("clearColor", 0xc22, 4, GL(ClearColor)(0.25f, 0.5f, 1, 0));
    KEPT("clearColor.outside", 0xc22, 4, GL(ClearColor)(2, -1, 0.5f, 1));
    KEPT("clearDepth.outside", 0xb73, 1, GL(ClearDepthf)(2));
    KEPT("clearDepth", 0xb73, 1, GL(ClearDepthf)(0.25f));
    KEPT("clearStencil", 0xb91, 1, GL(ClearStencil)(5));
    KEPT("depthRange", 0xb70, 2, GL(DepthRangef)(0.25f, 0.75f));
    KEPT("depthMask", 0xb72, 1, GL(DepthMask)(0));
    KEPT("colorMask", 0xc23, 4, GL(ColorMask)(1, 0, 1, 0));
    KEPT("scissor", 0xc10, 4, GL(Scissor)(1, 2, 3, 4));
    KEPT("viewport", 0xba2, 4, GL(Viewport)(1, 2, 3, 4));
    KEPT("stencil.func", 0xb92, 1, GL(StencilFunc)(0x203, 7, 0x3f));
    KEPT("stencil.ref", 0xb97, 1, );
    KEPT("stencil.valueMask", 0xb93, 1, );
    KEPT("stencil.writeMask", 0xb98, 1, GL(StencilMask)(0x1f));
    if (which == 2) {
        KEPT("blendColor", 0x8005, 4, GL(BlendColor)(0.25f, 0.5f, 2, -1));
        GL(StencilFuncSeparate)(0x405, 0x204, 3, 0x2f);
        GL(StencilOpSeparate)(0x405, 0x1e01, 0x1e02, 0x1e03);
        GL(StencilMaskSeparate)(0x405, 0x15);
        KEPT("stencil.back.func", 0x8800, 1, );
        KEPT("stencil.back.fail", 0x8801, 1, );
        KEPT("stencil.back.depthFail", 0x8802, 1, );
        KEPT("stencil.back.pass", 0x8803, 1, );
        KEPT("stencil.back.ref", 0x8ca3, 1, );
        KEPT("stencil.back.valueMask", 0x8ca4, 1, );
        KEPT("stencil.back.writeMask", 0x8ca5, 1, );
        KEPT("stencil.front.func", 0xb92, 1, );
        KEPT("stencil.front.writeMask", 0xb98, 1, );
    }
    KEPT("mipmapHint", 0x8192, 1, GL(Hint)(0x8192, 0x1102));
    KEPT("unpackAlignment", 0xcf5, 1, GL(PixelStorei)(0xcf5, 2));
    KEPT("packAlignment", 0xd05, 1, GL(PixelStorei)(0xd05, 8));
    KEPT("activeTexture", 0x84e0, 1, GL(ActiveTexture)(0x84c1));
    GL(ActiveTexture)(0x84c0);
    if (which == 1) {
        KEPT("colour", 0xb00, 4, GL(Color4f)(0.25f, 0.5f, 1, 0.75f));
        KEPT("normal.first", 0xb02, 3, );
        KEPT("normal", 0xb02, 3, GL(Normal3f)(0.5f, 1, 0));
        KEPT("textureCoordinates", 0xb03, 4, GL(MultiTexCoord4f)(0x84c0, 2, 3, 4, 5));
        KEPT("pointSize.first", 0xb11, 1, );
        KEPT("pointSize", 0xb11, 1, GL(PointSize)(4.5f));
        KEPT("pointSizeMin", 0x8126, 1, GL(PointParameterf)(0x8126, 2));
        KEPT("pointSizeMax.first", 0x8127, 1, );
        KEPT("pointSizeMax", 0x8127, 1, GL(PointParameterf)(0x8127, 20));
        KEPT("pointFade", 0x8128, 1, GL(PointParameterf)(0x8128, 3));
        const GLfloat three[8] = {1, 0.5f, 0.25f};
        KEPT("pointAttenuation", 0x8129, 3, GL(PointParameterfv)(0x8129, three));
        KEPT("shadeModel.first", 0xb54, 1, );
        KEPT("shadeModel", 0xb54, 1, GL(ShadeModel)(0x1d00));
        KEPT("logicOp.first", 0xbf0, 1, );
        KEPT("logicOp", 0xbf0, 1, GL(LogicOp)(0x1506));
        KEPT("alphaFunc.first", 0xbc1, 1, );
        KEPT("alphaFunc", 0xbc1, 1, GL(AlphaFunc)(0x204, 0.5f));
        KEPT("alphaRef", 0xbc2, 1, );
        KEPT("alphaRef.outside", 0xbc2, 1, GL(AlphaFunc)(0x204, 2));
        const GLfloat four[8] = {0.25f, 0.5f, 0.75f, 1};
        KEPT("lightModel.ambient.first", 0xb53, 4, );
        KEPT("lightModel.ambient", 0xb53, 4, GL(LightModelfv)(0xb53, four));
        KEPT("lightModel.twoSide", 0xb52, 1, GL(LightModelf)(0xb52, 1));
        KEPT("fog.mode.first", 0xb65, 1, );
        KEPT("fog.mode", 0xb65, 1, GL(Fogf)(0xb65, 0x2601));
        KEPT("fog.density", 0xb62, 1, GL(Fogf)(0xb62, 0.5f));
        KEPT("fog.start", 0xb63, 1, GL(Fogf)(0xb63, 2.5f));
        KEPT("fog.end", 0xb64, 1, GL(Fogf)(0xb64, 9));
        KEPT("fog.colour", 0xb66, 4, GL(Fogfv)(0xb66, four));
        KEPT("hint.perspective", 0xc50, 1, GL(Hint)(0xc50, 0x1101));
        KEPT("hint.pointSmooth", 0xc51, 1, GL(Hint)(0xc51, 0x1101));
        KEPT("hint.lineSmooth", 0xc52, 1, GL(Hint)(0xc52, 0x1101));
        KEPT("hint.fog", 0xc54, 1, GL(Hint)(0xc54, 0x1101));
        KEPT("matrixMode", 0xba0, 1, GL(MatrixMode)(0x1701));
        KEPT("projectionDepth", 0xba4, 1, GL(PushMatrix)());
        GL(PopMatrix)();
        KEPT("modelviewDepth", 0xba3, 1, GL(MatrixMode)(0x1700); GL(PushMatrix)(); GL(PushMatrix)());
        GL(PopMatrix)();
        GL(PopMatrix)();
        KEPT("textureDepth", 0xba5, 1, );
        // GL_OES_matrix_get: the floats bit for bit, of a glGetIntegerv alone.
        GLint asBits[16];
        GL(LoadIdentity)();
        GL(Scalef)(0.5f, 2, 1);
        KEPT("modelview", 0xba6, 16, );
        GL(GetIntegerv)(0x898d, asBits);
        say(@"ES1.modelview.bits", [NSString stringWithFormat:@"%x %x %x %x", asBits[0], asBits[1], asBits[5], asBits[15]]);
        KEPT("clientActiveTexture", 0x84e1, 1, GL(ClientActiveTexture)(0x84c1));
        GL(ClientActiveTexture)(0x84c0);
        KEPT("subpixelBits", 0xd50, 1, );
        KEPT("colour.outside", 0xb00, 4, GL(Color4f)(2, -1, 0.5f, 1));
        const GLfloat wide[8] = {2, -1, 0.5f, 1};
        KEPT("fog.colour.outside", 0xb66, 4, GL(Fogfv)(0xb66, wide));
        GLfloat asFloats[5] = {-77, -77, -77, -77, -77};
        GLint asInts[5] = {-77, -77, -77, -77, -77};
        GL(TexEnvfv)(0x2300, 0x2201, wide);
        GL(GetTexEnvfv)(0x2300, 0x2201, asFloats);
        GL(GetTexEnviv)(0x2300, 0x2201, asInts);
        say(@"ES1.environment.colour",
            [NSString stringWithFormat:@"%g %g %g %g %g | %d %d %d %d %d, error %x", asFloats[0], asFloats[1],
                                       asFloats[2], asFloats[3], asFloats[4], asInts[0], asInts[1], asInts[2], asInts[3],
                                       asInts[4], GL(GetError)()]);
    }
}

// Every name each glGet answers, with how many values it writes for it where
// that is not one, and for glGetFloatv the values, which are what a context has
// before anything is set.
static void FWGLNames(int which, FWGLSay say) {
    NSString *const api = which == 1 ? @"ES1" : @"ES2";
    for (int call = 0; call < 3; call++) {
        NSMutableString *out = [NSMutableString string];
        for (GLenum name = 0; name < 0x10000; name++) {
            GLint words[64];
            for (int i = 0; i < 64; i++) words[i] = 0x7fc0dead;
            while (GL(GetError)()) {
            }
            if (call == 0) GL(GetFloatv)(name, (GLfloat *)words);
            else if (call == 1) GL(GetIntegerv)(name, words);
            else GL(GetBooleanv)(name, (GLboolean *)words);
            if (GL(GetError)()) continue;
            int count = 0;
            if (call == 2) {
                static const GLubyte none[4] = {0xad, 0xde, 0xc0, 0x7f};
                for (int i = 0; i < 256; i++)
                    if (((GLubyte *)words)[i] != none[i % 4]) count = i + 1;
            } else {
                for (int i = 0; i < 64; i++)
                    if (words[i] != 0x7fc0dead) count = i + 1;
            }
            [out appendFormat:@"%@%x", out.length ? @" " : @"", name];
            if (count != 1) [out appendFormat:@":%d", count];
            // The floats themselves, of what no call has set yet.
            for (int i = 0; call == 0 && i < count && i < 16; i++)
                [out appendFormat:@"%@%g", i ? @"," : @"=", ((GLfloat *)words)[i]];
        }
        static NSString *const calls[] = {@"glGetFloatv", @"glGetIntegerv", @"glGetBooleanv"};
        say([NSString stringWithFormat:@"%@.%@", api, calls[call]], out);
    }
}

// ---- the texture environment, of ES 1.1
//
// What it makes of a texture and a colour: each mode and each of the
// combiner's functions, with a texture of each base format, drawn over the
// whole of the framebuffer and read back, red green blue alpha. Combined are
// the texture and the primary colour, and the third argument is the constant
// colour's alpha, as ES 1.1 has them from the beginning.
static void FWGLEnvironment(FWGLSay say) {
    static const struct {
        const char *name;
        GLint mode, combine;
    } modes[] = {{"modulate", 0x2100, 0},          {"replace", 0x1e01, 0},           {"decal", 0x2101, 0},
                 {"add", 0x104, 0},                {"blend", 0xbe2, 0},              {"combine.modulate", 0x8570, 0x2100},
                 {"combine.replace", 0x8570, 0x1e01}, {"combine.add", 0x8570, 0x104}, {"combine.addSigned", 0x8570, 0x8574},
                 {"combine.interpolate", 0x8570, 0x8575}, {"combine.subtract", 0x8570, 0x84e7},
                 {"combine.dot3", 0x8570, 0x86ae}, {"combine.dot3Alpha", 0x8570, 0x86af}};
    static const struct {
        const char *name;
        GLenum format;
        GLubyte texel[32];
    } formats[] = {{"ALPHA", 0x1906, {102}},          {"LUMINANCE", 0x1909, {153}}, {"LUMINANCE_ALPHA", 0x190a, {153, 102}},
                   {"RGB", 0x1907, {204, 102, 51}}, {"RGBA", 0x1908, {204, 102, 51, 153}}};
    static const GLfloat corners[] = {-1, -1, 1, -1, -1, 1, 1, 1}, middle[] = {0, 0, 1, 0, 0, 1, 1, 1};
    static const GLfloat constant[8] = {0.9f, 0.3f, 0.7f, 0.25f};
    GL(Enable)(GL_TEXTURE_2D);
    GL(EnableClientState)(0x8074);
    GL(EnableClientState)(0x8078);
    GL(VertexPointer)(2, GL_FLOAT, 0, corners);
    GL(TexCoordPointer)(2, GL_FLOAT, 0, middle);
    GL(PixelStorei)(GL_UNPACK_ALIGNMENT, 1);
    for (int i = 0; i < (int)(sizeof formats / sizeof *formats); i++) {
        GLuint t[8] = {0};
        GL(GenTextures)(1, t);
        GL(BindTexture)(GL_TEXTURE_2D, t[0]);
        GL(TexParameteri)(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        GL(TexParameteri)(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        GL(TexImage2D)(GL_TEXTURE_2D, 0, formats[i].format, 1, 1, 0, formats[i].format, GL_UNSIGNED_BYTE, formats[i].texel);
        for (int m = 0; m < (int)(sizeof modes / sizeof *modes); m++) {
            GL(TexEnvi)(0x2300, 0x2200, modes[m].mode);
            GL(TexEnvfv)(0x2300, 0x2201, constant);
            if (modes[m].combine) {
                GL(TexEnvi)(0x2300, 0x8571, modes[m].combine);
                // The dot products are the colour's alone.
                GL(TexEnvi)(0x2300, 0x8572, modes[m].combine >= 0x86ae ? 0x2100 : modes[m].combine);
            }
            GL(Color4f)(0.6f, 0.8f, 0.4f, 0.5f);
            GL(ClearColor)(0, 0, 0, 0);
            GL(Clear)(GL_COLOR_BUFFER_BIT);
            GL(DrawArrays)(GL_TRIANGLE_STRIP, 0, 4);
            GLubyte p[4] = {0, 0, 0, 0};
            GL(ReadPixels)(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, p);
            const GLenum e = GL(GetError)();
            say([NSString stringWithFormat:@"%s.%s", modes[m].name, formats[i].name],
                [NSString stringWithFormat:@"%d %d %d %d%@", p[0], p[1], p[2], p[3],
                                           e ? [NSString stringWithFormat:@", error %x", e] : @""]);
        }
        GL(DeleteTextures)(1, t);
    }
}

// ---- a colour a primitive
//
// Which vertex's colour each primitive of a draw has, one after the other, read
// where it is halfway, or the pixel's red, green and blue where it is none's:
// six vertices of six colours ("colours"), or of six normals under a light from
// the front ("lit"), and with GL_FLAT and with GL_SMOOTH. A texture's
// coordinates run over a primitive either way ("textured": the texel on its
// left and on its right, in the colour of a vertex), and GL_FLAT draws the
// pixels GL_SMOOTH does, of corners between pixels and with the back faces
// culled and the front ones ("covers").
static NSString *whoseColour(int x, int y, BOOL lit) {
    static const GLubyte of[6][3] = {{255, 0, 0}, {0, 255, 0}, {0, 0, 255}, {255, 255, 0}, {0, 255, 255}, {255, 0, 255}};
    GLubyte p[4] = {0, 0, 0, 0};
    GL(ReadPixels)(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, p);
    for (int v = 0; v < 6; v++) {
        int far = 0;
        for (int i = 0; i < 3; i++) far = MAX(far, abs(p[i] - (lit ? 40 * (v + 1) : of[v][i])));
        if (far <= 3) return [NSString stringWithFormat:@"%d", v];
    }
    return [NSString stringWithFormat:@"(%d %d %d)", p[0], p[1], p[2]];
}

// An array in a buffer of its own, left bound, given thirty-two bytes at a time.
static void inABuffer(GLuint buffer, const void *of, GLsizeiptr bytes) {
    GL(BindBuffer)(GL_ARRAY_BUFFER, buffer);
    GL(BufferData)(GL_ARRAY_BUFFER, bytes, NULL, GL_STATIC_DRAW);
    for (GLsizeiptr at = 0; at < bytes; at += 32) GL(BufferSubData)(GL_ARRAY_BUFFER, at, 32, (const char *)of + at);
}

// Which of a target 32 wide's pixels are drawn on, by their alpha.
static void drawnOn(BOOL *on) {
    for (int y = 0; y < 32; y++) {
        GLubyte row[128] = {0};
        GL(ReadPixels)(0, y, 32, 1, GL_RGBA, GL_UNSIGNED_BYTE, row);
        for (int x = 0; x < 32; x++) on[y * 32 + x] = row[x * 4 + 3] != 0;
    }
}

static void FWGLFlat(FWGLSay say) {
    static const GLubyte colours[32] = {255, 0,   0, 255, 0, 255, 0,   255, 0,   0, 255, 255,
                                        255, 255, 0, 255, 0, 255, 255, 255, 255, 0, 255, 255};
    // The corners in pixels of a target 32 wide, and where each primitive is read.
    static const struct {
        const char *name;
        GLenum mode;
        int vertices, primitives;
        GLfloat at[16];
        int read[8];
    } kinds[] = {
        {"triangles", 4, 6, 2, {0, 0, 16, 0, 0, 16, 16, 16, 32, 16, 16, 32}, {4, 4, 20, 20}},
        {"strip", 5, 6, 4, {0, 0, 0, 32, 16, 0, 16, 32, 32, 0, 32, 32}, {4, 8, 11, 24, 20, 8, 27, 24}},
        {"fan", 6, 6, 4, {0, 0, 32, 0, 32, 16, 32, 32, 16, 32, 0, 32}, {24, 6, 26, 20, 18, 26, 6, 24}},
        {"lines", 1, 6, 3, {4.5f, 4.5f, 20.5f, 4.5f, 4.5f, 12.5f, 20.5f, 12.5f, 4.5f, 20.5f, 20.5f, 20.5f}, {12, 4, 12, 12, 12, 20}},
        {"lineStrip", 3, 4, 3, {4.5f, 4.5f, 20.5f, 4.5f, 20.5f, 20.5f, 4.5f, 20.5f}, {12, 4, 20, 12, 12, 20}},
        {"lineLoop", 2, 4, 4, {4.5f, 4.5f, 20.5f, 4.5f, 20.5f, 20.5f, 4.5f, 20.5f}, {12, 4, 20, 12, 12, 20, 4, 12}}};
    static const GLushort order[20] = {5, 4, 3, 2, 1, 0};
    GLfloat normals[24] = {0};
    GLuint buffers[8] = {0};
    GL(GenBuffers)(4, buffers);
    for (int v = 0; v < 6; v++) {
        const GLfloat z = 40.0f * (v + 1) / 255.0f;
        normals[v * 3] = sqrtf(1.0f - z * z), normals[v * 3 + 1] = 0, normals[v * 3 + 2] = z;
    }
    static const GLfloat front[8] = {0, 0, 1, 0}, white[8] = {1, 1, 1, 1}, black[8] = {0, 0, 0, 1};
    GL(MatrixMode)(0x1701);
    GL(LoadIdentity)();
    GL(Scalef)(1 / 16.0f, 1 / 16.0f, 1);
    GL(Translatef)(-16, -16, 0);
    GL(EnableClientState)(0x8074);
    GL(Lightfv)(0x4000, 0x1203, front);
    GL(LightModelfv)(0xb53, black);
    GL(Materialfv)(0x408, 0x1200, black);
    GL(Materialfv)(0x408, 0x1201, white);
    for (int lit = 0; lit < 2; lit++) {
        GL(DisableClientState)(lit ? 0x8076 : 0x8075);
        GL(EnableClientState)(lit ? 0x8075 : 0x8076);
        inABuffer(buffers[0], colours, sizeof colours);
        GL(ColorPointer)(4, GL_UNSIGNED_BYTE, 0, NULL);
        inABuffer(buffers[1], normals, sizeof normals);
        GL(NormalPointer)(GL_FLOAT, 0, NULL);
        if (lit) GL(Enable)(0xb50), GL(Enable)(0x4000);
        for (int k = 0; k < (int)(sizeof kinds / sizeof *kinds); k++) {
            inABuffer(buffers[2], kinds[k].at, sizeof kinds[k].at);
            GL(VertexPointer)(2, GL_FLOAT, 0, NULL);
            for (int how = 0; how < 3; how++) {
                GL(ShadeModel)(how == 2 ? 0x1d01 : 0x1d00);
                GL(ClearColor)(0.5f, 0.5f, 0.5f, 1);
                GL(Clear)(GL_COLOR_BUFFER_BIT);
                // The elements name the vertices from the last to the first.
                if (how == 1) GL(DrawElements)(kinds[k].mode, kinds[k].vertices, GL_UNSIGNED_SHORT, order + 6 - kinds[k].vertices);
                else GL(DrawArrays)(kinds[k].mode, 0, kinds[k].vertices);
                NSMutableArray *const whose = [NSMutableArray array];
                for (int i = 0; i < kinds[k].primitives; i++)
                    [whose addObject:whoseColour(kinds[k].read[i * 2], kinds[k].read[i * 2 + 1], lit)];
                const GLenum e = GL(GetError)();
                static const char *const names[] = {"flat", "flat.elements", "smooth"};
                say([NSString stringWithFormat:@"%s.%s.%s", lit ? "lit" : "colours", kinds[k].name, names[how]],
                    [NSString stringWithFormat:@"%@%@", [whose componentsJoinedByString:@" "],
                                               e ? [NSString stringWithFormat:@", error %x", e] : @""]);
            }
        }
    }
    GL(Disable)(0xb50);
    GL(DisableClientState)(0x8075);
    GL(EnableClientState)(0x8076);
    static const GLfloat between[16] = {3.2f, 5.7f, 21.6f, 4.3f, 8.9f, 17.1f, 27.4f, 15.8f, 12.3f, 28.6f, 29.7f, 26.2f};
    inABuffer(buffers[2], between, sizeof between);
    GL(VertexPointer)(2, GL_FLOAT, 0, NULL);
    GL(ClearColor)(0, 0, 0, 0);
    GL(Enable)(GL_CULL_FACE);
    for (int k = 0; k < (int)(sizeof kinds / sizeof *kinds); k++) {
        NSMutableArray *const faces = [NSMutableArray array];
        for (int front = 0; front < 2; front++) {
            BOOL on[2][1024];
            GL(CullFace)(front ? GL_FRONT : GL_BACK);
            for (int smooth = 0; smooth < 2; smooth++) {
                GL(ShadeModel)(smooth ? 0x1d01 : 0x1d00);
                GL(Clear)(GL_COLOR_BUFFER_BIT);
                GL(DrawArrays)(kinds[k].mode, 0, 6);
                drawnOn(on[smooth]);
            }
            int drawn = 0, other = 0;
            for (int i = 0; i < 1024; i++) drawn += on[1][i], other += on[0][i] != on[1][i];
            [faces addObject:other ? [NSString stringWithFormat:@"%d others", other] : drawn ? @"the same" : @"none"];
        }
        say([NSString stringWithFormat:@"covers.%s", kinds[k].name], [faces componentsJoinedByString:@", "]);
    }
    GL(Disable)(GL_CULL_FACE);
    static const GLubyte texels[32] = {255, 255, 255, 255, 0, 0, 0, 255};
    static const GLfloat across[8] = {0, 0, 0, 1, 1, 0, 1, 1};
    static const GLfloat corners[8] = {0, 0, 0, 32, 32, 0, 32, 32};
    GLuint t[8] = {0};
    GL(GenTextures)(1, t);
    GL(BindTexture)(GL_TEXTURE_2D, t[0]);
    GL(TexParameteri)(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    GL(TexParameteri)(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    GL(TexImage2D)(GL_TEXTURE_2D, 0, GL_RGBA, 2, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, texels);
    GL(Enable)(GL_TEXTURE_2D);
    GL(EnableClientState)(0x8078);
    GL(BindBuffer)(GL_ARRAY_BUFFER, 0);
    GL(TexCoordPointer)(2, GL_FLOAT, 0, across);
    GL(VertexPointer)(2, GL_FLOAT, 0, corners);
    GL(ShadeModel)(0x1d00);
    GL(DrawArrays)(GL_TRIANGLE_STRIP, 0, 4);
    say(@"textured.strip.flat", [NSString stringWithFormat:@"%@ %@, %@ %@", whoseColour(6, 4, NO), whoseColour(20, 4, NO),
                                                           whoseColour(12, 28, NO), whoseColour(26, 28, NO)]);
    GL(DeleteTextures)(1, t);
    GL(DeleteBuffers)(4, buffers);
}

// ---- a buffer mapped into memory
//
// What GL_OES_mapbuffer says of a buffer of each kind: none bound, a name that
// was given no data yet, one given none of it, and one of sixteen bytes. A
// step's answer is what the call returned -- a pointer as yes or no -- and its
// error.
static NSString *bufferIs(GLenum pname) {
    GLint is = -7;
    GL(GetBufferParameteriv)(GL_ARRAY_BUFFER, pname, &is);
    const GLenum e = GL(GetError)();
    return e ? [NSString stringWithFormat:@"%x error %x", is, e] : [NSString stringWithFormat:@"%x", is];
}

static NSString *mapped(GLenum access) {
    const BOOL there = GL(MapBufferOES)(GL_ARRAY_BUFFER, access) != NULL;
    const GLenum e = GL(GetError)();
    return [NSString stringWithFormat:@"%@%@", there ? @"yes" : @"no", e ? [NSString stringWithFormat:@" error %x", e] : @""];
}

static NSString *unmapped(void) {
    const int said = GL(UnmapBufferOES)(GL_ARRAY_BUFFER);
    const GLenum e = GL(GetError)();
    return [NSString stringWithFormat:@"%d%@", said, e ? [NSString stringWithFormat:@" error %x", e] : @""];
}

static NSString *raised(void) { return [NSString stringWithFormat:@"%x", GL(GetError)()]; }

static void FWGLBuffers(int which, FWGLSay say) {
    static const GLubyte bytes[32] = {1, 2, 3, 4, 5, 6, 7, 8};
    const GLenum kWrite = 0x88B9, kRead = 0x88B8, kBoth = 0x88BA;
    for (int kind = 0; kind < 4; kind++) {
        static const char *const kinds[] = {"none", "unfilled", "of-nothing", "of-sixteen"};
        NSString *const name = [NSString stringWithFormat:@"ES%d.%s", which, kinds[kind]];
        GLuint b[8] = {0};
        NSMutableArray *const said = [NSMutableArray array];
        if (kind) GL(GenBuffers)(1, b);
        [said addObject:[NSString stringWithFormat:@"is one %d", GL(IsBuffer)(b[0])]];
        GL(BindBuffer)(GL_ARRAY_BUFFER, b[0]);
        [said addObject:[NSString stringWithFormat:@"bound %d", GL(IsBuffer)(b[0])]];
        if (kind > 1) GL(BufferData)(GL_ARRAY_BUFFER, kind == 2 ? 0 : 16, NULL, GL_DYNAMIC_DRAW);
        [said addObject:[@"made " stringByAppendingString:raised()]];
        [said addObject:[@"size " stringByAppendingString:bufferIs(0x8764)]];
        [said addObject:[@"usage " stringByAppendingString:bufferIs(0x8765)]];
        [said addObject:[@"is mapped " stringByAppendingString:bufferIs(0x88BC)]];
        [said addObject:[@"unmap " stringByAppendingString:unmapped()]];
        [said addObject:[@"map " stringByAppendingString:mapped(kWrite)]];
        [said addObject:[@"is mapped " stringByAppendingString:bufferIs(0x88BC)]];
        [said addObject:[@"again " stringByAppendingString:mapped(kWrite)]];
        GL(BufferSubData)(GL_ARRAY_BUFFER, 0, 4, bytes);
        [said addObject:[@"four bytes into it " stringByAppendingString:raised()]];
        [said addObject:[@"unmap " stringByAppendingString:unmapped()]];
        [said addObject:[@"again " stringByAppendingString:unmapped()]];
        GL(BufferSubData)(GL_ARRAY_BUFFER, 0, 0, bytes);
        [said addObject:[@"no bytes into it " stringByAppendingString:raised()]];
        GL(BufferSubData)(GL_ARRAY_BUFFER, 0, 4, bytes);
        [said addObject:[@"four " stringByAppendingString:raised()]];
        say(name, [said componentsJoinedByString:@", "]);

        [said removeAllObjects];
        [said addObject:[@"to read " stringByAppendingString:mapped(kRead)]];
        [said addObject:[@"unmap " stringByAppendingString:unmapped()]];
        [said addObject:[@"both " stringByAppendingString:mapped(kBoth)]];
        [said addObject:[@"unmap " stringByAppendingString:unmapped()]];
        [said addObject:[@"for 1 " stringByAppendingString:mapped(1)]];
        [said addObject:[@"unmap " stringByAppendingString:unmapped()]];
        say([name stringByAppendingString:@".access"], [said componentsJoinedByString:@", "]);

        // New contents under a mapping, and a buffer deleted under one.
        [said removeAllObjects];
        [said addObject:[@"map " stringByAppendingString:mapped(kWrite)]];
        GL(BufferData)(GL_ARRAY_BUFFER, 8, bytes, GL_STATIC_DRAW);
        [said addObject:[@"given eight " stringByAppendingString:raised()]];
        [said addObject:[@"size " stringByAppendingString:bufferIs(0x8764)]];
        [said addObject:[@"is mapped " stringByAppendingString:bufferIs(0x88BC)]];
        [said addObject:[@"unmap " stringByAppendingString:unmapped()]];
        [said addObject:[@"map " stringByAppendingString:mapped(kWrite)]];
        if (kind) GL(DeleteBuffers)(1, b);
        [said addObject:[@"deleted " stringByAppendingString:raised()]];
        [said addObject:[@"unmap " stringByAppendingString:unmapped()]];
        say([name stringByAppendingString:@".renewed"], [said componentsJoinedByString:@", "]);
        GL(BindBuffer)(GL_ARRAY_BUFFER, 0);
        while (GL(GetError)()) {
        }

        // GL_EXT_map_buffer_range's: from, how much, and what for -- 1 to read,
        // 2 to write, 4 and 8 what was there is not wanted, 0x10 flushed by hand.
        static const int ranges[][3] = {{0, 0, 2}, {0, 16, 2}, {4, 4, 2}, {4, 16, 2}, {-1, 4, 2}, {0, -1, 2}, {0, 16, 0}, {0, 16, 1}, {0, 16, 3}, {0, 16, 6}, {0, 16, 5}, {0, 16, 0x12},
                                        {0, 16, 0x11}, {0, 16, 0x40}, {0, 16, 0x42}};
        if (kind) GL(GenBuffers)(1, b);
        GL(BindBuffer)(GL_ARRAY_BUFFER, b[0]);
        if (kind > 1) GL(BufferData)(GL_ARRAY_BUFFER, kind == 2 ? 0 : 16, NULL, GL_DYNAMIC_DRAW);
        [said removeAllObjects];
        while (GL(GetError)()) {
        }
        for (int i = 0; i < (int)(sizeof ranges / sizeof *ranges); i++) {
            const int *const r = ranges[i];
            // No bytes of a buffer that has some ended the phone's driver now and then.
            if (!r[1] && kind == 3) continue;
            const BOOL there = GL(MapBufferRangeEXT)(GL_ARRAY_BUFFER, r[0], r[1], r[2]) != NULL;
            NSString *const e = raised();
            GL(FlushMappedBufferRangeEXT)(GL_ARRAY_BUFFER, 0, 4);
            NSString *const flushed = raised();
            [said addObject:[NSString stringWithFormat:@"%d+%d for %x %@ %@, flushed %@, unmap %@", r[0], r[1], r[2],
                                                       there ? @"yes" : @"no", e, flushed, unmapped()]];
        }
        say([name stringByAppendingString:@".range"], [said componentsJoinedByString:@"; "]);
        if (kind) GL(DeleteBuffers)(1, b);
        while (GL(GetError)()) {
        }
    }
}
