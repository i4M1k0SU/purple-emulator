// The two GL backends, run against each other. See ios32/gl_diff.h for why.
//
// The whole of the method is that the same sequence of ios32_gl* calls is run
// twice -- once with metalGlEnable not called, so FORWARD_IF_GL sends every one
// of them to the real OpenGL ES driver, and once with it called, so metal_gl.mm
// answers them -- and the two framebuffers are read back and subtracted. There
// is nothing here that says what a case *should* draw. That is deliberate: an
// expected picture written by hand is as likely to record what the author
// believed as what GL specifies, and the failure this harness exists to catch
// is exactly the one where a call is answered and answered differently.
//
// Two arrangements are forced by what metal_gl.mm can do and are worth knowing
// before reading a result:
//
//   * Every case renders into a framebuffer object with a texture attached,
//     never into the drawable. Both arms therefore read back an RGBA8 texture
//     of their own with the same contents in the same order, rather than one
//     reading a BGRA drawable and swapping.
//
//   * The harness makes a CAMetalLayer, hands it to metalGlAttachLayer, and
//     never presents it. ensureEncoder takes a frame before it opens any pass
//     -- an offscreen one included, on purpose, so that a guest which
//     composites through a texture presents in the same command buffer -- and
//     with a layer that frame has a drawable, as an app's with a view does.
//     Without one a pass into a texture now opens in a frame with no drawable
//     (see openOffscreenFrame), where it used to be dropped; the layer keeps
//     the cases measuring the frames they always measured. A case that quietly
//     failed to open a pass would read back an untouched texture, which is why
//     every result carries the backend's own offscreen_passes count: a Metal
//     arm that never opened a pass is a broken measurement rather than a black
//     picture.
//
// The ES 1.1 cases go through GlesBridge::call, symbol name and register frame
// and all, because that shim is where ES 1.1 lives -- it is not a set of C
// functions anything could call. It is also the same code in both arms: it
// emits ES 2.0 calls, and which backend answers those is the whole of the
// difference. That makes those cases a test of metal_gl.mm and of glsl_msl.cpp
// against the driver, for the exact shaders the shim generates.
#include "ios32/gl_diff.h"

#include <TargetConditionals.h>

#if !TARGET_OS_IPHONE

namespace ios32 {
std::string glDiffRunIfAsked() { return {}; }
}  // namespace ios32

#else

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <OpenGLES/EAGL.h>
#import <QuartzCore/CAEAGLLayer.h>
#import <QuartzCore/CAMetalLayer.h>

#include <OpenGLES/ES2/gl.h>
#include <OpenGLES/ES2/glext.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <set>
#include <string>
#include <vector>

#include "ios32/gles_bridge.h"
#include "ios32/guest_memory.h"
#include "ios32/libc_bridge.h"
#include "ios32/metal_gl.h"

// Last, and after the framework headers, exactly as gles_bridge.mm includes it:
// every gl* below is really ios32_gl*, which is the only reason one body can be
// run through two backends.
#include "ios32/gl_dispatch.h"

namespace ios32 {
namespace {

// 64x64 rather than a screen. Every case is drawn on pixel boundaries at this
// size (see quad()), the read-back is 16 KB, and a disagreement is countable by
// eye in the map the report prints.
constexpr int kW = 64, kH = 64;

// The ES 1.1 enums ES 2.0's headers dropped. Spelled here for the same reason
// gles_bridge.mm spells them: the pipeline that gave them meaning is gone from
// the header, and the guests still send them.
constexpr GLenum kGlModelview = 0x1700, kGlProjection = 0x1701,
                 kGlTextureMatrix = 0x1702;
constexpr GLenum kGlTextureEnv = 0x2300, kGlTextureEnvMode = 0x2200;
constexpr GLenum kGlModulate = 0x2100, kGlDecal = 0x2101, kGlAdd = 0x0104,
                 kGlReplace = 0x1E01;
constexpr GLenum kGlVertexArray = 0x8074, kGlColorArray = 0x8076,
                 kGlTexCoordArray = 0x8078;
constexpr GLenum kGlTexture2D = 0x0DE1, kGlAlphaTest = 0x0BC0;
constexpr GLenum kGlPointSpriteOES = 0x8861, kGlCoordReplaceOES = 0x8862,
                 kGlPointSizeArrayOES = 0x8B9C;
constexpr GLenum kGlClipPlane0 = 0x3000;
constexpr GLenum kGlFog = 0x0B60;
constexpr GLenum kGlFogDensity = 0x0B62, kGlFogStart = 0x0B63,
                 kGlFogEnd = 0x0B64, kGlFogMode = 0x0B65, kGlFogColor = 0x0B66;
constexpr GLenum kGlExp = 0x0800, kGlExp2 = 0x0801, kGlLinear = 0x2601;
constexpr GLenum kGlLighting = 0x0B50, kGlLight0 = 0x4000;
constexpr GLenum kGlAmbient = 0x1200, kGlDiffuse = 0x1201, kGlSpecular = 0x1202,
                 kGlPosition = 0x1203, kGlSpotDirection = 0x1204,
                 kGlSpotExponent = 0x1205, kGlSpotCutoff = 0x1206,
                 kGlQuadraticAtten = 0x1209;
constexpr GLenum kGlEmission = 0x1600, kGlShininess = 0x1601;
constexpr GLenum kGlLightModelAmbient = 0x0B53;
constexpr GLenum kGlColorMaterial = 0x0B57, kGlNormalArray = 0x8075;
constexpr GLenum kGlFrontAndBack = 0x0408;
// GL_DEPTH24_STENCIL8_OES, which is what the guests attach to both the depth
// and the stencil point.
constexpr GLenum kDepth24Stencil8 = 0x88F0;
constexpr GLenum kGlMatrixPalette = 0x8840;
constexpr GLenum kGlMatrixIndexArray = 0x8844, kGlWeightArray = 0x86AD;
constexpr GLenum kGlGreater = 0x0204;

// ---------------------------------------------------------------- the arms

// What one arm produced, and what it says about itself. The two notes are the
// evidence that the arms were different code paths at all: a harness whose
// arms silently became the same one would report a clean run, which is the
// failure mode that matters most here.
struct Arm {
    std::vector<uint8_t> px;
    bool drew = false;
    std::string renderer;          // GL_RENDERER as that arm answers it
    uint64_t offscreen_passes = 0; // Metal's own count; zero on the GL arm
    GLenum error = GL_NO_ERROR;    // whatever the case left in glGetError
    // The case declined to run here: a program that would not link, in
    // practice. Kept apart from "drew nothing" because the two want opposite
    // readings -- a refusal both arms agree on is the two backends agreeing,
    // and a refusal only one of them makes is the disagreement itself.
    bool refused = false;
    std::string why;
    // The arm could not be set up at all -- an ES 3.0 case on a runtime with no
    // ES 3.0. Distinct from `refused`, which is a backend declining a case it
    // understood: there is no measurement here to read either way, so the case
    // is skipped rather than counted as a disagreement.
    bool unavailable = false;
    // Every pixel the same colour. An agreement between two of these is weak
    // evidence and is marked as such: it may be a case whose result really is
    // one colour, or it may be a case that put no geometry on the screen at
    // all, and from the pixels alone the two are the same picture. Twelve of
    // the shader pairings were the second kind before the second draw in
    // drawThroughUnknownProgram existed -- three of the vertex shaders carry a
    // translation of -2 in x inside them -- and they sat in the report as
    // twelve rows of zero.
    bool blank = false;
};

bool uniformColour(const std::vector<uint8_t>& px) {
    if (px.size() < 4) return true;
    for (size_t i = 4; i < px.size(); i += 4)
        if (memcmp(&px[i], &px[0], 4) != 0) return false;
    return true;
}

struct Verdict {
    std::string name;
    std::string what;
    bool ran = false;
    std::string skipped;
    // One backend would not link what the other did. Not a pixel difference --
    // there is nothing to compare -- but a disagreement, and counted as one.
    bool one_sided_refusal = false;
    int differing = 0;   // pixels past the tolerance
    int exact = 0;       // pixels differing at all
    int worst = 0;       // worst single-channel delta, before any tolerance
    int at_x = -1, at_y = -1;
    uint8_t gles[4] = {}, metal[4] = {};
    Arm gl_arm, metal_arm;
};

// ---------------------------------------------------------------- geometry

// A quad in normalised device coordinates, as two triangles.
//
// The corners are chosen so that the edges land exactly on pixel boundaries at
// 64x64: x = -1 is column 0 and x = 0 is column 32, so a quad from -1 to 0
// covers columns 0..31 whole and leaves no fragment that either rasteriser
// could reasonably decide differently. That is what lets the tolerance stay a
// tolerance for arithmetic rounding rather than a cover for edge rules -- see
// the report for the argument.
void quad(float* out, float x0, float y0, float x1, float y1, float z) {
    const float v[6][3] = {{x0, y0, z}, {x1, y0, z}, {x0, y1, z},
                           {x1, y0, z}, {x1, y1, z}, {x0, y1, z}};
    memcpy(out, v, sizeof v);
}

// ------------------------------------------------------------ ES 2.0 setup

const char* kVs =
    "attribute vec3 a_pos;\n"
    "attribute vec4 a_col;\n"
    "attribute vec2 a_uv;\n"
    "varying vec4 v_col;\n"
    "varying vec2 v_uv;\n"
    "void main() {\n"
    "  v_col = a_col;\n"
    "  v_uv = a_uv;\n"
    "  gl_Position = vec4(a_pos, 1.0);\n"
    "}\n";

const char* kFsColour =
    "precision mediump float;\n"
    "varying vec4 v_col;\n"
    "void main() { gl_FragColor = v_col; }\n";

const char* kFsTexture =
    "precision mediump float;\n"
    "varying vec4 v_col;\n"
    "varying vec2 v_uv;\n"
    "uniform sampler2D u_tex;\n"
    "void main() { gl_FragColor = texture2D(u_tex, v_uv) * v_col; }\n";

// One GL_POINTS sprite, and a fragment shader that paints gl_PointCoord itself
// rather than sampling through it: the picture is then the coordinate, and a
// sprite whose corners are in the wrong place says so in a colour rather than
// in a texel that might have come from anywhere.
const char* kVsPoint =
    "attribute vec3 a_pos;\n"
    "void main() {\n"
    "  gl_PointSize = 16.0;\n"
    "  gl_Position = vec4(a_pos, 1.0);\n"
    "}\n";

const char* kFsPointCoord =
    "precision mediump float;\n"
    "void main() { gl_FragColor = vec4(gl_PointCoord.x, gl_PointCoord.y, 0.0, 1.0); }\n";

GLuint buildProgram(const char* vs_src, const char* fs_src, std::string* log) {
    GLuint vs = glCreateShader(GL_VERTEX_SHADER);
    GLuint fs = glCreateShader(GL_FRAGMENT_SHADER);
    glShaderSource(vs, 1, &vs_src, nullptr);
    glShaderSource(fs, 1, &fs_src, nullptr);
    glCompileShader(vs);
    glCompileShader(fs);
    for (GLuint s : {vs, fs}) {
        GLint ok = GL_FALSE;
        glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
        if (ok) continue;
        char info[1024] = {0};
        glGetShaderInfoLog(s, sizeof info - 1, nullptr, info);
        if (log) *log = info;
        return 0;
    }
    GLuint p = glCreateProgram();
    glAttachShader(p, vs);
    glAttachShader(p, fs);
    // Fixed by name rather than asked for afterwards, so that the two arms
    // cannot answer with different slots for the same attribute and turn a
    // linker difference into a picture difference.
    glBindAttribLocation(p, 0, "a_pos");
    glBindAttribLocation(p, 1, "a_col");
    glBindAttribLocation(p, 2, "a_uv");
    glLinkProgram(p);
    GLint ok = GL_FALSE;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        char info[1024] = {0};
        glGetProgramInfoLog(p, sizeof info - 1, nullptr, info);
        if (log) *log = info;
        return 0;
    }
    return p;
}

// A 2x2 RGBA texture with four distinct texels, sampled NEAREST so that each
// quadrant of a quad takes exactly one of them and nothing depends on how the
// two backends round a filter weight.
GLuint checkerTexture(bool with_alpha_gradient = false) {
    const uint8_t plain[16] = {255, 0,   0,   255,    // red
                               0,   255, 0,   255,    // green
                               0,   0,   255, 255,    // blue
                               255, 255, 0,   255};   // yellow
    const uint8_t graded[16] = {255, 0,   0,   0,     // transparent red
                                0,   255, 0,   80,
                                0,   0,   255, 180,
                                255, 255, 0,   255};
    GLuint t = 0;
    glGenTextures(1, &t);
    glBindTexture(GL_TEXTURE_2D, t);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE,
                 with_alpha_gradient ? graded : plain);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    return t;
}

// ------------------------------------------------------------- the context
//
// Everything a case is handed. The guest half of it -- an address space, a
// heap and a register frame -- exists only for the ES 1.1 cases, which reach
// the shim the way a guest does.
struct Ctx {
    GuestMemory* memory = nullptr;
    GuestHeap* heap = nullptr;
    GlesBridge* gles = nullptr;
    CpuState cpu;
    bool metal = false;   // which arm is running, for a case that must know
    // The harness's own framebuffer, so that a case which binds a second one
    // can come back to it. Only the run knows the name -- makeTarget generates
    // it -- and a case that guessed zero would draw into the drawable on one
    // arm and into nothing on the other. See backToTarget.
    GLuint target_fbo = 0;
    // Gives the bound renderbuffer a drawable's storage, as
    // -renderbufferStorage:fromDrawable: does: a CAEAGLLayer through the
    // arm's EAGLContext on one side, the harness's Metal layer on the other.
    std::function<bool()> storage_from_drawable;
    // Set by a case that could not run here at all -- a program this backend
    // will not link. Without it a refusal reads as a picture, and the picture
    // it reads as is whatever the readback found, which is not a fact about
    // this case at all.
    bool refused = false;
    std::string why;

    void refuse(const std::string& reason) {
        refused = true;
        why = reason;
        // An info log ends in a newline and often carries several, and this
        // goes on one line of a table.
        for (char& ch : why)
            if (ch == '\n' || ch == '\r') ch = ' ';
        while (!why.empty() && why.back() == ' ') why.pop_back();
    }

    // Copies bytes into guest memory and answers the guest address.
    uint32_t put(const void* p, size_t n) {
        uint32_t a = heap->alloc(static_cast<uint32_t>(n));
        if (a && p) memcpy(memory->host(a), p, n);
        return a;
    }
    uint32_t putf(std::initializer_list<float> f) {
        std::vector<float> v(f);
        return put(v.data(), v.size() * sizeof(float));
    }

    // One ES 1.1 entry point, called the way the guest calls it: the first four
    // words in r0-r3 and the rest on the guest's own stack, which is what
    // gles_bridge.mm's Args reads. Floats are passed as their bits, because
    // these guests are built softfp and that is where the shim looks for them.
    void gl1(const char* sym, std::initializer_list<uint32_t> args) {
        cpu.r[0] = cpu.r[1] = cpu.r[2] = cpu.r[3] = 0;
        int i = 0;
        for (uint32_t a : args) {
            if (i < 4) {
                cpu.r[i] = a;
            } else {
                memory->write<uint32_t>(cpu.sp() + 4 * (i - 4), a);
            }
            ++i;
        }
        std::string err;
        if (!gles->call(sym, cpu, *memory, *heap, &err)) {
            NSLog(@"ios32: gldiff: %s is not a GL entry point this bridge answers", sym);
        }
    }
};

uint32_t f2u(float f) {
    uint32_t u;
    memcpy(&u, &f, 4);
    return u;
}

struct Case {
    std::string name;
    std::string what;
    std::function<void(Ctx&)> body;
    // Whether the GL arm needs an ES 3.0 context. Only the GL arm has a context
    // at all -- the Metal arm is metalGlEnable and a layer -- so this decides
    // one half of the pair and nothing about the other. A case that asks for
    // one on a runtime that has no ES 3.0 refuses on the GL arm and is reported
    // as refused rather than compared, which is the same treatment a program
    // neither backend will link gets.
    bool es3 = false;
};

// ----------------------------------------------------------------- the run

// The offscreen target, built the same way in both arms because it is built
// out of the same ios32_gl* calls.
bool makeTarget(GLuint* tex, GLuint* fbo) {
    glGenTextures(1, tex);
    glBindTexture(GL_TEXTURE_2D, *tex);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, kW, kH, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    // Depth and stencil in one buffer, attached twice. Two separate
    // renderbuffers is legal ES 2.0 and is not what the guests build: every
    // one of the three that names GL_STENCIL_ATTACHMENT attaches the same
    // renderbuffer to both points, because GL_DEPTH24_STENCIL8_OES is what
    // the hardware of the era actually had. Testing the shape the apps use is
    // the point of having a harness at all.
    GLuint depth = 0;
    glGenRenderbuffers(1, &depth);
    glBindRenderbuffer(GL_RENDERBUFFER, depth);
    glRenderbufferStorage(GL_RENDERBUFFER, kDepth24Stencil8, kW, kH);
    glGenFramebuffers(1, fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, *fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, *tex, 0);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, depth);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_STENCIL_ATTACHMENT, GL_RENDERBUFFER,
                              depth);
    // Off the unit again. Leaving the colour attachment bound where a draw
    // could sample it is a feedback loop neither specification defines, and it
    // also costs a render pass: the shim reads whatever texture is bound back
    // once per instance as a diagnostic, and that read closes the pass a draw
    // had opened.
    glBindTexture(GL_TEXTURE_2D, 0);
    glViewport(0, 0, kW, kH);
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (st != GL_FRAMEBUFFER_COMPLETE) {
        NSLog(@"ios32: gldiff: offscreen framebuffer is %#x, not complete", st);
        return false;
    }
    // Not part of any case: a target every case starts from the same colour
    // makes "this case drew nothing" a legible result rather than whatever the
    // allocator left behind, and makes the two arms comparable when a case
    // draws over only part of it.
    glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
    glClearDepthf(1.0f);
    glClearStencil(0);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
    return true;
}

Arm runArm(const Case& c, bool metal, CAMetalLayer* layer, GuestMemory& memory,
           uint32_t heap_base, uint32_t heap_size) {
    Arm arm;
    EAGLContext* ctx = nil;

    if (metal) {
        std::string err;
        if (!metalGlEnable(&err)) {
            NSLog(@"ios32: gldiff: Metal would not start: %s", err.c_str());
            return arm;
        }
        if (!metalGlAttachLayer(layer, &err)) {
            NSLog(@"ios32: gldiff: the layer was refused: %s", err.c_str());
            metalGlReset();
            return arm;
        }
    } else {
        // A context of its own per case, rather than one for the run. GL state
        // belongs to a context, and a fresh one is the only way to be sure this
        // case starts from GL's defaults -- which is the state metalGlReset
        // leaves the other arm in, so it is what makes the two comparable.
        //
        // ES 3.0 for the cases that need it, and a refusal rather than a silent
        // fallback if the runtime has none: an ES 2.0 context would answer
        // glBindVertexArray and glMapBufferRange with GL_INVALID_OPERATION and
        // the case would read as a picture that disagreed.
        ctx = [[EAGLContext alloc]
            initWithAPI:c.es3 ? kEAGLRenderingAPIOpenGLES3 : kEAGLRenderingAPIOpenGLES2];
        if (!ctx || ![EAGLContext setCurrentContext:ctx]) {
            NSLog(@"ios32: gldiff: no ES %d context", c.es3 ? 3 : 2);
            if (c.es3) {
                arm.unavailable = true;
                arm.why = "this runtime has no OpenGL ES 3.0 context";
            }
            [ctx release];
            return arm;
        }
    }

    if (const GLubyte* r = glGetString(GL_RENDERER)) arm.renderer = (const char*)r;

    // A heap and a register frame per arm, so nothing an arm allocates can
    // reach the other one.
    GuestHeap heap;
    heap.init(&memory, heap_base, heap_size);
    GlesBridge gles;
    Ctx cx;
    cx.memory = &memory;
    cx.heap = &heap;
    cx.gles = &gles;
    cx.metal = metal;
    cx.cpu.sp() = heap_base + heap_size + 0x8000;
    // A return address a draw's origin can be recognised by in a trace. The
    // low bit is what the guest's bl would have left set; the shim clears it.
    cx.cpu.lr() = 0xd1ff0001;
    CAEAGLLayer* eagl_layer = nil;
    if (metal) {
        cx.storage_from_drawable = [layer] {
            std::string err;
            return metalGlAttachLayer(layer, &err);
        };
    } else {
        eagl_layer = [[CAEAGLLayer alloc] init];
        eagl_layer.contentsScale = 1.0;
        eagl_layer.bounds = CGRectMake(0, 0, kW, kH);
        cx.storage_from_drawable = [ctx, eagl_layer] {
            return [ctx renderbufferStorage:GL_RENDERBUFFER fromDrawable:eagl_layer] == YES;
        };
    }

    GLuint tex = 0, fbo = 0;
    if (makeTarget(&tex, &fbo)) {
        cx.target_fbo = fbo;
        while (glGetError() != GL_NO_ERROR) {}
        c.body(cx);
        arm.error = glGetError();
        arm.refused = cx.refused;
        arm.why = cx.why;
        arm.px.resize(size_t(kW) * kH * 4);
        glReadPixels(0, 0, kW, kH, GL_RGBA, GL_UNSIGNED_BYTE, arm.px.data());
        arm.blank = uniformColour(arm.px);
        arm.drew = true;
    }

    if (metal) {
        arm.offscreen_passes = metalGlStats().offscreen_passes;
        // Everything this arm made goes with it, and the backend stands down so
        // that the next case's GL arm really is the GL arm. See metalGlReset.
        metalGlReset();
    } else {
        [EAGLContext setCurrentContext:nil];
        [ctx release];
        [eagl_layer release];
    }
    return arm;
}

// ------------------------------------------------------------------- cases

// Positions, colours and texture coordinates for a quad, put where the two
// arms will read the same host bytes.
struct Quad {
    float pos[18];
    float col[24];
    float uv[12];
};

void quadColours(float* out, const float rgba[4]) {
    for (int i = 0; i < 6; ++i) memcpy(out + 4 * i, rgba, 4 * sizeof(float));
}

void quadUv(float* out) {
    const float v[6][2] = {{0, 0}, {1, 0}, {0, 1}, {1, 0}, {1, 1}, {0, 1}};
    memcpy(out, v, sizeof v);
}

// Draws one quad through the plain ES 2.0 program. Everything the ES 2.0 cases
// have in common lives here so that each case is only its own difference.
void drawQuad(GLuint prog, const Quad& q, bool textured) {
    glUseProgram(prog);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, q.pos);
    glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, 0, q.col);
    if (textured) {
        glEnableVertexAttribArray(2);
        glVertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, 0, q.uv);
    }
    glDrawArrays(GL_TRIANGLES, 0, 6);
}

Quad makeQuad(float x0, float y0, float x1, float y1, float z, const float rgba[4]) {
    Quad q{};
    quad(q.pos, x0, y0, x1, y1, z);
    quadColours(q.col, rgba);
    quadUv(q.uv);
    return q;
}

// ES 1.1: the projection and the arrays every fixed-function case starts from.
//
// glOrthof(0, 64, 0, 64, -1, 1) makes one unit one pixel, so a quad from 8 to
// 56 covers columns 8..55 whole -- the same pixel-boundary argument the NDC
// quads make, in the space an app of this era actually works in.
void ffBegin(Ctx& cx) {
    cx.gl1("_glMatrixMode", {kGlProjection});
    cx.gl1("_glLoadIdentity", {});
    cx.gl1("_glOrthof", {f2u(0.0f), f2u(64.0f), f2u(0.0f), f2u(64.0f), f2u(-1.0f),
                         f2u(1.0f)});
    cx.gl1("_glMatrixMode", {kGlModelview});
    cx.gl1("_glLoadIdentity", {});
}

// A fixed-function quad's four corners as a triangle strip, in the ortho space
// above.
uint32_t ffQuadPositions(Ctx& cx, float x0, float y0, float x1, float y1) {
    return cx.putf({x0, y0, x1, y0, x0, y1, x1, y1});
}

uint32_t ffQuadTexcoords(Ctx& cx) {
    return cx.putf({0, 0, 1, 0, 0, 1, 1, 1});
}

// A second framebuffer with a texture of its own, bound and cleared, for the
// cases that draw into one and then sample what came out.
//
// Colour only. The harness's target carries depth and stencil because the
// guests attach them; this one is the picture and nothing else, so that a case
// built on it measures the attachment's rows and not a depth format.
//
// The clear colour is one no case draws with, so "the texture was never drawn
// into at all" and "it was drawn into and read from the wrong end" are two
// different pictures rather than two shades of black.
bool renderToTexture(GLuint* tex, GLuint* fbo, int size) {
    glGenTextures(1, tex);
    glBindTexture(GL_TEXTURE_2D, *tex);
    std::vector<uint8_t> zero(static_cast<size_t>(size) * size * 4, 0);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, size, size, 0, GL_RGBA, GL_UNSIGNED_BYTE,
                 zero.data());
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    // Off the unit while it is being drawn into, for the reason makeTarget
    // gives: a colour attachment left bound where a draw could sample it is a
    // feedback loop neither specification defines.
    glBindTexture(GL_TEXTURE_2D, 0);
    glGenFramebuffers(1, fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, *fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, *tex, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return false;
    glViewport(0, 0, size, size);
    glClearColor(0.0f, 0.0f, 0.35f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    return true;
}

// Back to the harness's own target, with the viewport it expects.
void backToTarget(Ctx& cx) {
    glBindFramebuffer(GL_FRAMEBUFFER, cx.target_fbo);
    glViewport(0, 0, kW, kH);
}

// The second and third vertex of each of a quad's two triangles exchanged, so
// that it faces away. Written out once here because two cases want it; see
// `cull-face`, which is where it started.
void reverseWinding(Quad* q) {
    for (int t = 0; t < 2; ++t) {
        for (int k = 0; k < 3; ++k) {
            float tmp = q->pos[t * 9 + 3 + k];
            q->pos[t * 9 + 3 + k] = q->pos[t * 9 + 6 + k];
            q->pos[t * 9 + 6 + k] = tmp;
        }
    }
}

std::vector<Case> buildCases() {
    std::vector<Case> cs;
    const float white[4] = {1, 1, 1, 1};
    const float red[4] = {1, 0, 0, 1};
    const float half_green[4] = {0, 1, 0, 0.5f};

#include "gl_diff/cases_es2.mm"

#include "gl_diff/cases_glsl_es1.mm"

#include "gl_diff/cases_vao_es3_origin.mm"

    return cs;
}

// -------------------------------------------------------- the shader pairs
//
// The GLSL sources under tests/shaders were written for the tests, and
// check_shaders() already proves they translate and that Apple's `metal`
// accepts the output. What it cannot say is whether the translation
// computes the same thing. So each pair is linked in both arms and drawn with
// the same attributes and the same uniforms, and the pixels are compared.
//
// The directory has to be named, because a simulator app can read the checked
// out tree and a phone cannot. Skipped rather than faked when it is absent.
std::vector<std::pair<std::string, std::string>> shaderPairs(const std::string& dir) {
    std::vector<std::string> vs, fs;
    NSString* d = @(dir.c_str());
    NSArray<NSString*>* names =
        [[NSFileManager defaultManager] contentsOfDirectoryAtPath:d error:nil];
    for (NSString* n in [names sortedArrayUsingSelector:@selector(compare:)]) {
        if ([n hasSuffix:@"_vs.glsl"]) vs.push_back(n.UTF8String);
        if ([n hasSuffix:@"_fs.glsl"]) fs.push_back(n.UTF8String);
    }
    std::vector<std::pair<std::string, std::string>> out;
    for (const std::string& v : vs) {
        for (const std::string& f : fs) {
            // 90/91 is the synthetic pair and is only matched with itself, the
            // same rule tests/run_tests.py pairs by.
            const bool v90 = v.rfind("90", 0) == 0, f91 = f.rfind("91", 0) == 0;
            if (v90 != f91) continue;
            out.emplace_back(v, f);
        }
    }
    return out;
}

std::string readFile(const std::string& path) {
    FILE* f = fopen(path.c_str(), "rb");
    if (!f) return {};
    std::string s;
    char buf[4096];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) s.append(buf, n);
    fclose(f);
    return s;
}

// Draws a quad through a program whose attribute and uniform names are not
// ours. Every active attribute is fed the quad's corners as a vec4 and every
// active uniform is given a fixed value chosen by type, so that the picture is
// something rather than the black an unfed shader would produce -- and the same
// something in both arms, which is all the comparison needs.
//
// `shift` is why this is called twice. Three of the vertex shaders take the
// last step of a 2D engine's projection themselves, after the matrix --
//
//     gl_Position.x -= gl_Position.w;
//     gl_Position.y = gl_Position.w - gl_Position.y;
//
// -- and a guest's shader can carry any such step, so a quad at the corners of
// clip space, through an identity matrix, can land entirely off the screen and
// the case compare two blank framebuffers. Once with identity and once with a
// translate of two, and every one of the shaders puts something on the screen
// in one of the two; the draw that misses contributes nothing, in both arms
// alike.
void drawThroughUnknownProgram(GLuint prog, GLuint tex, float shift) {
    static const float corners[6][4] = {{-1, -1, 0, 1}, {1, -1, 0, 1}, {-1, 1, 0, 1},
                                        {1, -1, 0, 1},  {1, 1, 0, 1},  {-1, 1, 0, 1}};
    const float ident[16] = {1,     0,     0, 0, 0, 1, 0, 0,
                             0,     0,     1, 0, shift, shift, 0, 1};
    glUseProgram(prog);
    GLint n = 0;
    glGetProgramiv(prog, GL_ACTIVE_ATTRIBUTES, &n);
    for (GLint i = 0; i < n; ++i) {
        char name[128] = {0};
        GLint size = 0;
        GLenum type = 0;
        glGetActiveAttrib(prog, i, sizeof name - 1, nullptr, &size, &type, name);
        GLint loc = glGetAttribLocation(prog, name);
        if (loc < 0) continue;
        int comps = type == GL_FLOAT_VEC2 ? 2 : type == GL_FLOAT_VEC3 ? 3 : 4;
        if (type == GL_FLOAT) comps = 1;
        glEnableVertexAttribArray((GLuint)loc);
        glVertexAttribPointer((GLuint)loc, comps, GL_FLOAT, GL_FALSE, 4 * sizeof(float),
                              corners);
    }
    glGetProgramiv(prog, GL_ACTIVE_UNIFORMS, &n);
    for (GLint i = 0; i < n; ++i) {
        char name[128] = {0};
        GLint size = 0;
        GLenum type = 0;
        glGetActiveUniform(prog, i, sizeof name - 1, nullptr, &size, &type, name);
        // An array uniform comes back as "u[0]"; the location of the whole run
        // is the location of its first element.
        GLint loc = glGetUniformLocation(prog, name);
        if (loc < 0) continue;
        static const float ident3[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
        std::vector<float> v;
        switch (type) {
            case GL_FLOAT_MAT4:
                for (GLint k = 0; k < size; ++k) v.insert(v.end(), ident, ident + 16);
                glUniformMatrix4fv(loc, size, GL_FALSE, v.data());
                break;
            case GL_FLOAT_MAT3:
                for (GLint k = 0; k < size; ++k) v.insert(v.end(), ident3, ident3 + 9);
                glUniformMatrix3fv(loc, size, GL_FALSE, v.data());
                break;
            case GL_FLOAT: v.assign(size, 0.5f); glUniform1fv(loc, size, v.data()); break;
            case GL_FLOAT_VEC2:
                v.assign(size * 2, 0.5f);
                glUniform2fv(loc, size, v.data());
                break;
            case GL_FLOAT_VEC3:
                v.assign(size * 3, 0.5f);
                glUniform3fv(loc, size, v.data());
                break;
            case GL_FLOAT_VEC4:
                v.assign(size * 4, 0.5f);
                glUniform4fv(loc, size, v.data());
                break;
            case GL_SAMPLER_2D: {
                std::vector<GLint> u(size, 0);
                glUniform1iv(loc, size, u.data());
                break;
            }
            default: {
                std::vector<GLint> u(size, 0);
                glUniform1iv(loc, size, u.data());
                break;
            }
        }
    }
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, tex);
    glDrawArrays(GL_TRIANGLES, 0, 6);
}

// ------------------------------------------------------------- the compare

void compare(Verdict& v, int tol) {
    const Arm& a = v.gl_arm;
    const Arm& b = v.metal_arm;
    if (a.px.size() != b.px.size() || a.px.empty()) return;
    for (int y = 0; y < kH; ++y) {
        for (int x = 0; x < kW; ++x) {
            const size_t i = (size_t(y) * kW + x) * 4;
            int worst = 0;
            for (int c = 0; c < 4; ++c) {
                int d = abs(int(a.px[i + c]) - int(b.px[i + c]));
                if (d > worst) worst = d;
            }
            if (worst == 0) continue;
            ++v.exact;
            if (worst > v.worst) v.worst = worst;
            if (worst <= tol) continue;
            if (v.differing == 0) {
                v.at_x = x;
                v.at_y = y;
                memcpy(v.gles, &a.px[i], 4);
                memcpy(v.metal, &b.px[i], 4);
            }
            ++v.differing;
        }
    }
}

// A picture of where the two disagree, at a quarter scale so 64x64 fits in
// sixteen lines. A count says how much and this says where, which is usually
// what names the cause: a band down one side is a viewport or a scissor, a
// hairline is an edge rule, and the whole square is a case that did not run.
std::string map(const Verdict& v, int tol) {
    if (v.gl_arm.px.size() != v.metal_arm.px.size() || v.gl_arm.px.empty()) return {};
    std::string s;
    for (int by = kH - 4; by >= 0; by -= 4) {
        s += "        ";
        for (int bx = 0; bx < kW; bx += 4) {
            int n = 0;
            for (int y = by; y < by + 4; ++y) {
                for (int x = bx; x < bx + 4; ++x) {
                    const size_t i = (size_t(y) * kW + x) * 4;
                    int worst = 0;
                    for (int c = 0; c < 4; ++c) {
                        int d = abs(int(v.gl_arm.px[i + c]) - int(v.metal_arm.px[i + c]));
                        if (d > worst) worst = d;
                    }
                    if (worst > tol) ++n;
                }
            }
            s += n == 0 ? '.' : n < 4 ? '-' : n < 12 ? '+' : '#';
        }
        s += '\n';
    }
    return s;
}

}  // namespace

std::string glDiffRunIfAsked() {
    const char* want = getenv("IOS32_GLDIFF");
    if (!want || !*want) return {};
    const char* tol_env = getenv("IOS32_GLDIFF_TOL");
    const int tol = tol_env ? atoi(tol_env) : 2;
    const char* shader_dir = getenv("IOS32_GLDIFF_SHADERS");

    // The guest address space the ES 1.1 arms put their arrays in. One for the
    // whole run and two heaps inside it, so that neither arm can be handed an
    // address the other one wrote.
    GuestMemory memory;
    std::string merr;
    constexpr uint32_t kHeapBase = 0x10000000, kHeapSize = 0x00100000;
    constexpr uint32_t kSpan = 2 * kHeapSize + 0x00020000;
    if (!memory.reserve(&merr) ||
        !memory.mapRange(kHeapBase, kSpan, kProtRead | kProtWrite, &merr) ||
        !memory.commit(&merr)) {
        NSLog(@"ios32: gldiff: no guest memory (%s)", merr.c_str());
        return {};
    }

    // Off the screen and never presented. metalGlAttachLayer sizes the drawable
    // from the layer's bounds times its contentsScale, so both are set here and
    // the scale is one -- the harness measures in pixels and a Retina layer
    // would silently make the drawable twice the size of the target.
    CAMetalLayer* layer = [[CAMetalLayer alloc] init];
    layer.contentsScale = 1.0;
    layer.bounds = CGRectMake(0, 0, kW, kH);
    layer.drawableSize = CGSizeMake(kW, kH);

    std::vector<Case> cases = buildCases();

    // The shader pairs, which are cases like any other once their sources are
    // in hand.
    std::string shader_note;
    if (shader_dir && *shader_dir) {
        auto pairs = shaderPairs(shader_dir);
        if (pairs.empty()) {
            shader_note = std::string("no *_vs.glsl / *_fs.glsl under ") + shader_dir;
        } else {
            for (auto& p : pairs) {
                std::string vs = readFile(std::string(shader_dir) + "/" + p.first);
                std::string fs = readFile(std::string(shader_dir) + "/" + p.second);
                if (vs.empty() || fs.empty()) continue;
                std::string name = "shader-" + p.first.substr(0, 2) + "+" +
                                   p.second.substr(0, 2);
                cases.push_back(
                    {name, "one of the GLSL pairs under tests/shaders, "
                           "linked and drawn in both backends",
                     [vs, fs](Ctx& cx) {
                         GLuint t = checkerTexture();
                         const char* v = vs.c_str();
                         const char* f = fs.c_str();
                         GLuint vsh = glCreateShader(GL_VERTEX_SHADER);
                         GLuint fsh = glCreateShader(GL_FRAGMENT_SHADER);
                         glShaderSource(vsh, 1, &v, nullptr);
                         glShaderSource(fsh, 1, &f, nullptr);
                         glCompileShader(vsh);
                         glCompileShader(fsh);
                         GLuint prog = glCreateProgram();
                         glAttachShader(prog, vsh);
                         glAttachShader(prog, fsh);
                         glLinkProgram(prog);
                         GLint ok = GL_FALSE;
                         glGetProgramiv(prog, GL_LINK_STATUS, &ok);
                         if (!ok) {
                             char info[512] = {0};
                             glGetProgramInfoLog(prog, sizeof info - 1, nullptr, info);
                             cx.refuse(info);
                             return;
                         }
                         drawThroughUnknownProgram(prog, t, 0.0f);
                         drawThroughUnknownProgram(prog, t, 2.0f);
                     }});
            }
        }
    } else {
        shader_note = "IOS32_GLDIFF_SHADERS was not set";
    }

    // A comma-separated list of prefixes narrows the run.
    std::vector<std::string> only;
    if (strcmp(want, "1") != 0 && strcmp(want, "all") != 0) {
        const char* p = want;
        while (*p) {
            const char* c = strchr(p, ',');
            only.emplace_back(p, c ? c - p : strlen(p));
            if (!c) break;
            p = c + 1;
        }
    }

    std::vector<Verdict> verdicts;
    for (const Case& c : cases) {
        if (!only.empty()) {
            bool keep = false;
            for (const std::string& pre : only)
                if (c.name.rfind(pre, 0) == 0) keep = true;
            if (!keep) continue;
        }
        Verdict v;
        v.name = c.name;
        v.what = c.what;
        NSLog(@"ios32: gldiff: %s", c.name.c_str());
        v.gl_arm = runArm(c, false, layer, memory, kHeapBase, kHeapSize);
        v.metal_arm = runArm(c, true, layer, memory, kHeapBase + kHeapSize, kHeapSize);
        v.ran = v.gl_arm.drew && v.metal_arm.drew;
        if (!v.ran) v.skipped = "one of the arms produced no pixels";
        if (v.gl_arm.unavailable || v.metal_arm.unavailable) {
            v.ran = false;
            v.skipped = v.gl_arm.unavailable ? v.gl_arm.why : v.metal_arm.why;
        }
        // A case both backends decline is the two of them agreeing, and there
        // is nothing to subtract: neither drew, so the pixels either arm hands
        // back are whatever was in its attachment. Counting that as a
        // disagreement would be reading undefined memory as a rendering
        // difference -- which is exactly the mistake this line exists to stop.
        if (v.ran && v.gl_arm.refused && v.metal_arm.refused) {
            v.ran = false;
            v.skipped = "both backends refused it: " + v.gl_arm.why;
        } else if (v.ran && (v.gl_arm.refused != v.metal_arm.refused)) {
            v.ran = false;
            v.skipped = std::string("only ") + (v.gl_arm.refused ? "OpenGL ES" : "Metal") +
                        " refused it: " +
                        (v.gl_arm.refused ? v.gl_arm.why : v.metal_arm.why);
            v.one_sided_refusal = true;
        }
        if (v.ran) compare(v, tol);
        verdicts.push_back(std::move(v));
    }

    // ---- the report

    std::string r;
    char line[512];
    snprintf(line, sizeof line,
             "--- the same GL calls through both backends, %dx%d, tolerance %d/255\n\n",
             kW, kH, tol);
    r += line;
    r += "Each case is run twice: once with metalGlEnable not called, so every\n"
         "ios32_gl* forwards to the real OpenGL ES driver, and once with it called.\n"
         "Both arms render into a framebuffer object with a texture attached and\n"
         "read it back with glReadPixels. Nothing here says what a case should\n"
         "draw; the driver is the oracle.\n\n";
    if (!shader_note.empty()) r += "The shader pairs were skipped: " + shader_note + ".\n\n";

    int failed = 0, ran = 0, declined = 0, one_sided = 0, blank = 0;
    for (const Verdict& v : verdicts) {
        if (v.one_sided_refusal) ++one_sided;
        if (!v.ran) {
            ++declined;
            continue;
        }
        ++ran;
        if (v.differing) ++failed;
        if (!v.differing && v.gl_arm.blank && v.metal_arm.blank) ++blank;
    }
    snprintf(line, sizeof line,
             "%d of %d cases were compared; %d of those disagree. The other %d could "
             "not be compared, and %d of *those* are a disagreement of their own -- "
             "one backend linked what the other refused.\n\n"
             "Agreements between two framebuffers of a single flat colour: %d. Those "
             "are marked, because that is weak evidence and is worth seeing -- a case "
             "whose answer really is one colour and a case that put no geometry on the "
             "screen are the same picture from here.\n\n",
             ran, (int)verdicts.size(), failed, declined, one_sided, blank);
    r += line;

    r += "    differing  worst  exact  case\n";
    for (const Verdict& v : verdicts) {
        if (!v.ran) {
            snprintf(line, sizeof line, "    %9s  %5s  %5s  %s  (%s)\n", "-", "-", "-",
                     v.name.c_str(), v.skipped.c_str());
            r += line;
            continue;
        }
        snprintf(line, sizeof line, "    %9d  %5d  %5d  %s%s\n", v.differing, v.worst,
                 v.exact, v.name.c_str(),
                 (!v.differing && v.gl_arm.blank && v.metal_arm.blank)
                     ? "  (flat in both arms -- weak evidence)"
                     : "");
        r += line;
    }
    r += "\n";

    for (const Verdict& v : verdicts) {
        if (!v.ran || !v.differing) continue;
        snprintf(line, sizeof line,
                 "\n--- %s\n    %s\n    %d of %d pixels differ by more than %d; worst "
                 "channel delta %d.\n"
                 "    first at (%d,%d): GL %02x%02x%02x%02x, Metal %02x%02x%02x%02x\n",
                 v.name.c_str(), v.what.c_str(), v.differing, kW * kH, tol, v.worst,
                 v.at_x, v.at_y, v.gles[0], v.gles[1], v.gles[2], v.gles[3], v.metal[0],
                 v.metal[1], v.metal[2], v.metal[3]);
        r += line;
        r += map(v, tol);
    }

    r += "\n--- the two arms really were two backends\n\n";
    r += "    case                        GL_RENDERER (GL arm) / (Metal arm)   passes\n";
    for (const Verdict& v : verdicts) {
        if (!v.gl_arm.drew || !v.metal_arm.drew) continue;
        snprintf(line, sizeof line, "    %-26s %s / %s   %llu\n", v.name.c_str(),
                 v.gl_arm.renderer.empty() ? "?" : v.gl_arm.renderer.c_str(),
                 v.metal_arm.renderer.empty() ? "?" : v.metal_arm.renderer.c_str(),
                 (unsigned long long)v.metal_arm.offscreen_passes);
        r += line;
    }

    NSString* path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES)[0]
                         stringByAppendingPathComponent:@"gldiff.txt"];
    [@(r.c_str()) writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSLog(@"ios32: gldiff: %d cases, %d disagree; report at %@", ran, failed, path);
    // Said in the log as well as written down. A run on a phone can only be
    // read through the log, and a report nobody can fetch is not a report.
    for (size_t at = 0; at < r.size(); at += 900) {
        NSLog(@"ios32: gldiff| %s", r.substr(at, 900).c_str());
    }

    [layer release];
    memory.release();
    return path.UTF8String;
}

}  // namespace ios32

#endif
