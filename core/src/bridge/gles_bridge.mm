// OpenGL ES 2.0 entry points.
//
// Almost every one of these is a direct forward; the work is that GL takes and
// returns pointers, and a guest pointer is a 32-bit offset into the guest
// window rather than something the host driver can dereference. Out-parameters
// need no copying back because the translated pointer aims at guest memory
// directly -- glGenTextures writes the names straight where the guest expects.
//
// Two cases are not direct forwards:
//   * glGetString returns a driver-owned string, which the guest cannot hold.
//     The bytes are copied into guest memory and the guest gets that address.
//   * glVertexAttribPointer's last argument is a buffer offset when a VBO is
//     bound and a client-side pointer when one is not, so it is only translated
//     in the second case.
#include <Foundation/Foundation.h>
#include <TargetConditionals.h>

#include <cmath>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "ios32/bridge_sym.h"
#include "ios32/gles_bridge.h"
#include "ios32/glk_effect.h"

// The rules that are functions of the bridge's state and nothing else, built
// on the macOS harness too so that m32run can ask them without a GL context.
#include "gles_bridge/es1_rules.mm"
#include "gles_bridge/ff_shaders.mm"
// And where each GL name enters GlesBridge::call, which the bridge asks of
// every import at load whichever platform it is built for.
#include "gles_bridge/entry_table.mm"

#if !TARGET_OS_IPHONE
// OpenGLES is an iOS framework. On the macOS harness there is nothing to
// forward to, so GL calls stay unimplemented and report themselves as such.
namespace ios32 {
bool GlesBridge::call(const std::string&, Interpreter&, GuestMemory&, GuestHeap&,
                      std::string*, uint16_t) {
    return false;
}
bool GlesBridge::call(const std::string&, CpuState&, GuestMemory&, GuestHeap&,
                      std::string*, uint16_t) {
    return false;
}
void cachePixelBufferWillBeRead(void*) {}
}  // namespace ios32

#else

#import <OpenGLES/EAGL.h>
#include <CoreVideo/CoreVideo.h>

#include <mutex>
#include <optional>

#include <OpenGLES/ES2/gl.h>
#include <OpenGLES/ES2/glext.h>

// Every gl* below is redirected to ios32_gl*, which forwards to the framework
// until Metal takes over. The argument decoding in this file is the same work
// either way, so it is not duplicated.
#include "ios32/gl_dispatch.h"
#include "ios32/metal_gl.h"
// What a call that waits lets go of; see waitOutside.
#include "ios32/objc_bridge.h"

// What the guest's EAGLContext is bound to when Metal is not answering.
//
// An app of this vintage asks for kEAGLRenderingAPIOpenGLES1 and then draws
// with glMatrixMode, glVertexPointer and glEnableClientState. None of those
// reach the driver here: the fixed-function pipeline below is reimplemented as
// four ES 2.0 shader programs, and every ES 1.1 entry point the guest calls is
// a bridged symbol that lands in this file and comes out as glUseProgram,
// glVertexAttribPointer and glEnableVertexAttribArray. Those are ES 2.0 calls,
// and an ES 1.1 context refuses every one of them -- glCreateShader answers 0,
// so the shader that will not compile has an empty info log, and the rest raise
// GL_INVALID_OPERATION. The frame comes out empty and the per-draw retry left a
// 77 MB log behind in the run that found this.
//
// So the context is made ES 2.0 whatever the guest asked for. The guest cannot
// tell, because it never issues an ES 1.1 call that reaches this context.
//
// -API answers what was asked for rather than what was made, which is the one
// place the difference is visible. A guest that branches on it is choosing
// between its own two pipelines, and the ES 1.1 one is the one this file
// implements; sending it down its shader path would ask it for entry points it
// may not even import. (The Metal stand-in answers 2 unconditionally -- there
// the guest's ES 1.1 calls land in this same shim regardless, so nothing reads
// it.)
//
// ES 3.0 is the one request that is *not* rewritten, and the reason is the
// mirror image of the ES 1.1 one. There is no shim here that turns ES 3.0 into
// something else; there is a driver that does ES 3.0, and the thirty-two entry
// points the census found unanswered are answered by forwarding to it (see the
// ES 3.0 block at the end of metal_gl.mm). An ES 3.0 context is a strict
// superset of ES 2.0, so nothing a guest could do with the one it asked for is
// lost -- and a guest that asks for ES 3.0 and is handed ES 2.0 does not find
// out until its first glBindVertexArray, which is a driver away from anything
// that could report it.
//
// It is not made the default for the other two, though it would work. The 26
// apps that ask for ES 1.1 or ES 2.0 today draw through an ES 2.0 context and
// have been measured doing it -- two guests both under Metal and under
// OpenGL ES, and 61 cases of the differential harness. Changing the context
// every one of them runs on, to gain nothing any of them uses, is a change with
// a regression surface and no benefit.
//
// A guest asking for ES 3.0 under Metal is refused; see -initWithAPI:.
@interface Ios32GLContext : EAGLContext {
    EAGLRenderingAPI asked_;
}
@end

// Which version this context is actually made at, given what the guest asked
// for. ES 1.1 and ES 2.0 both become ES 2.0, for the reason above; ES 3.0 stays
// ES 3.0, because it is the one request there is a real implementation of.
static EAGLRenderingAPI ios32MadeAPI(EAGLRenderingAPI asked) {
    return asked == kEAGLRenderingAPIOpenGLES3 ? kEAGLRenderingAPIOpenGLES3
                                               : kEAGLRenderingAPIOpenGLES2;
}

@implementation Ios32GLContext

- (id)initWithAPI:(EAGLRenderingAPI)api {
    // ES 2.0 is on every device and every simulator that can host this, so a
    // nil here is not the ES1-only case -- it is the same failure the guest
    // would have had with its own argument, and it handles that already.
    //
    // ES 3.0 is a different matter: a device or a simulator runtime that has no
    // ES 3.0 gives nil, and nil is the *right* answer to pass on. It is how an
    // app of this era asks whether ES 3.0 is there at all -- Unity's
    // GfxDeviceGLES30 is chosen exactly when this returns non-nil, and its
    // GfxDeviceGLES20 when it does not -- so answering with an ES 2.0 context
    // would take a guest that had a working ES 2.0 renderer and send it down
    // its ES 3.0 one instead.
    self = [super initWithAPI:ios32MadeAPI(api)];
    if (self) {
        self->asked_ = api;
        // Always said, because which one the guest asked for is the first thing
        // to know about a frame that did not appear -- and the reason is only
        // named in the case that has one.
        NSLog(@"ios32: guest asked EAGLContext for ES %u, made ES %u%s", (unsigned)api,
              (unsigned)ios32MadeAPI(api),
              api == kEAGLRenderingAPIOpenGLES1
                  ? " -- the fixed-function shim is ES 2.0 shaders"
                  : "");
    } else if (api == kEAGLRenderingAPIOpenGLES3) {
        NSLog(@"ios32: this device has no OpenGL ES 3.0; the guest is told so");
    }
    return self;
}

- (id)initWithAPI:(EAGLRenderingAPI)api sharegroup:(EAGLSharegroup*)group {
    self = [super initWithAPI:ios32MadeAPI(api) sharegroup:group];
    if (self) self->asked_ = api;
    return self;
}

- (EAGLRenderingAPI)API {
    return asked_;
}

@end

namespace ios32 {

namespace {

// The renderer's question about a client-side array: how far past this host
// address the guest region it lies in goes. See metalGlNoteClientExtent.
size_t clientExtent(const void* p, const void* ctx) {
    const GuestMemory& memory = *static_cast<const GuestMemory*>(ctx);
    const uint64_t off = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(p) -
                                               reinterpret_cast<uintptr_t>(memory.base()));
    if (reinterpret_cast<uintptr_t>(p) < reinterpret_cast<uintptr_t>(memory.base()) ||
        off >= GuestMemory::kAddressSpace)
        return SIZE_MAX;
    const uint32_t g = static_cast<uint32_t>(off);
    const uint32_t end = memory.regionEnd(g);
    return end > g ? end - g : 0;
}

class Args {
public:
    Args(CpuState& cpu, GuestMemory& memory) : cpu_(cpu), memory_(memory) {}
    uint32_t u() {
        if (core_ < 4) return cpu_.r[core_++];
        uint32_t v = memory_.read<uint32_t>(cpu_.sp() + stack_);
        stack_ += 4;
        return v;
    }
    int32_t i() { return static_cast<int32_t>(u()); }
    float f() {
        uint32_t bits = u();
        float v;
        memcpy(&v, &bits, 4);
        return v;
    }

private:
    CpuState& cpu_;
    GuestMemory& memory_;
    uint32_t core_ = 0, stack_ = 0;
};

// Which buffer the arrays are read out of, asked of GL rather than remembered.
// The same question glDrawElements asks about the element buffer and for the
// same reason: a second copy of a piece of GL state is a copy that can be
// wrong, and the two readings decide opposite meanings for the same argument --
// a pointer into the guest, or an offset into a buffer.
GLint boundArrayBuffer() {
    GLint v = 0;
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &v);
    return v;
}

// The program in use, asked for the same reason; see metalGlProgramInUse.
GLint programInUse() {
    if (metalGlActive()) return static_cast<GLint>(metalGlProgramInUse());
    GLint v = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &v);
    return v;
}

// The buffer bound to a target, asked of GL for the same reason. Nought for a
// target with nothing bound to it and for one that is no buffer target.
uint32_t bufferBoundTo(GLenum target) {
    GLenum binding = 0;
    switch (target) {
        case GL_ARRAY_BUFFER: binding = GL_ARRAY_BUFFER_BINDING; break;
        case GL_ELEMENT_ARRAY_BUFFER: binding = GL_ELEMENT_ARRAY_BUFFER_BINDING; break;
        case GL_COPY_READ_BUFFER: binding = GL_COPY_READ_BUFFER_BINDING; break;
        case GL_COPY_WRITE_BUFFER: binding = GL_COPY_WRITE_BUFFER_BINDING; break;
        case GL_PIXEL_PACK_BUFFER: binding = GL_PIXEL_PACK_BUFFER_BINDING; break;
        case GL_PIXEL_UNPACK_BUFFER: binding = GL_PIXEL_UNPACK_BUFFER_BINDING; break;
        case GL_TRANSFORM_FEEDBACK_BUFFER:
            binding = GL_TRANSFORM_FEEDBACK_BUFFER_BINDING;
            break;
        case GL_UNIFORM_BUFFER: binding = GL_UNIFORM_BUFFER_BINDING; break;
        default: return 0;
    }
    GLint v = 0;
    glGetIntegerv(binding, &v);
    return static_cast<uint32_t>(v);
}

// Whether the context the guest draws with is an ES 3.0 one -- the only kind
// with ES 3.0 state to ask about.
bool es3Context() {
    EAGLContext* c = [EAGLContext currentContext];
    return c && c.API >= kEAGLRenderingAPIOpenGLES3;
}

// Says a thing once and then stops. A limit that is reported from inside a
// frame loop is reported sixty times a second, and the sixtieth costs as much
// as the first while saying nothing new.
void once(const char* what) {
    static std::unordered_map<std::string, bool> seen;
    if (seen.count(what)) return;
    seen[what] = true;
    NSLog(@"ios32: gl: %s", what);
}

// Which run of GL calls the per-call trace covers. Read once, because the
// question is asked of every entry point this file answers. See the trace
// lambda in GlesBridge::call for why the window moves at all.
uint64_t traceFirst() {
    static uint64_t at = [] {
        const char* v = getenv("IOS32_GLTRACE");
        return v ? strtoull(v, nullptr, 10) : 0;
    }();
    return at;
}

uint64_t traceCount() {
    static uint64_t n = [] {
        const char* v = getenv("IOS32_GLTRACE");
        const char* comma = v ? strchr(v, ',') : nullptr;
        return comma ? strtoull(comma + 1, nullptr, 10) : 1500;
    }();
    return n;
}

// IOS32_FFWATCH: on, and the per-frame trail of colour/array/draw calls it
// accumulates and flushes at glClear. Deduplicated by the whole frame, so a
// static screen prints its one frame's sequence once -- which is what tells a
// per-vertex-coloured draw apart from a flat one whose current colour is black.
bool ffWatchOn() {
    static const bool on = getenv("IOS32_FFWATCH") != nullptr;
    return on;
}
std::string& ffWatchTrail() {
    static std::string trail;
    return trail;
}
// A run of identical events collapses to one token and a count. A frame of this
// app is thirty of the same draw in a row, and the log drops a line that long --
// so the repeats are what has to go before the colour changes between them can
// be read at all.
std::string& ffWatchLast() {
    static std::string last;
    return last;
}
int& ffWatchRun() {
    static int n = 0;
    return n;
}
void ffWatchFlushRun() {
    if (ffWatchRun() <= 0) return;
    ffWatchTrail() += ffWatchLast();
    if (ffWatchRun() > 1) {
        char m[16];
        snprintf(m, sizeof m, "*%d", ffWatchRun());
        ffWatchTrail() += m;
    }
    ffWatchTrail() += " ";
    ffWatchRun() = 0;
    ffWatchLast().clear();
}
void ffWatchAppend(const char* tok) {
    if (!ffWatchOn()) return;
    if (ffWatchRun() > 0 && ffWatchLast() == tok) {
        ++ffWatchRun();
        return;
    }
    ffWatchFlushRun();
    ffWatchLast() = tok;
    ffWatchRun() = 1;
}

// The ES 1.1 enums the ES 2.0 headers dropped along with the pipeline that gave
// them meaning. The two matrix modes named here are the ends of the run of
// three; projection sits between them.
constexpr GLenum kModelview = 0x1700, kTextureMatrix = 0x1702;
// The texture environment, which ES 2.0 dropped along with the pipeline that
// read it -- so the names are spelled here rather than come from a header.
constexpr GLenum kTextureEnv = 0x2300, kTextureEnvMode = 0x2200;
// The modes, in the order FfTexEnv numbers them.
constexpr GLenum kEnvModes[] = {0x2100 /* GL_MODULATE */, 0x1E01 /* GL_REPLACE */,
                                0x2101 /* GL_DECAL */, 0x0104 /* GL_ADD */,
                                0x8570 /* GL_COMBINE */, 0x0BE2 /* GL_BLEND */};
// The parameters that only mean anything under GL_COMBINE. The three
// sources and the three operands are consecutive in each of their four runs,
// so each run is named by its first and indexed from there.
constexpr GLenum kCombineRgb = 0x8571, kCombineAlpha = 0x8572;
constexpr GLenum kSrc0Rgb = 0x8580, kSrc0Alpha = 0x8588;
constexpr GLenum kOperand0Rgb = 0x8590, kOperand0Alpha = 0x8598;
constexpr GLenum kTextureEnvColour = 0x2201;
// The filter-control target, which is not the environment target and
// carries one parameter: the level-of-detail bias.
constexpr GLenum kFilterControl = 0x8500, kLodBias = 0x8501;
constexpr GLenum kVertexArray = 0x8074, kNormalArray = 0x8075,
                 kColorArray = 0x8076, kTexCoordArray = 0x8078;
// OES_point_sprite and OES_point_size_array: the switch, the environment
// parameter that hands a unit the sprite's own coordinates (set through the
// switch's enum as a texture environment target), and the per-point size
// array. Together they are how cocos2d's CCParticleSystemPoint draws a
// particle: one GL_POINTS vertex each, sized from the array, textured across
// the point with no texture coordinate array at all.
constexpr GLenum kPointSpriteOES = 0x8861, kCoordReplaceOES = 0x8862;
constexpr GLenum kPointSizeArrayOES = 0x8B9C;
// The matrix palette's own enums. GL_MATRIX_PALETTE_OES is both the matrix mode
// the bones are loaded through and the capability that makes them replace the
// modelview matrix, so the one number does for both.
// ES 1.1's alpha test: the switch, and the one comparison that needs naming
// because ffBind treats it as "no test at all" rather than building a shader
// whose branch can never discard.
constexpr GLenum kAlphaTest = 0x0BC0;
constexpr GLenum kClipPlane0 = 0x3000;
constexpr int kAlphaAlways = 0x0207;
constexpr GLenum kMatrixPalette = 0x8840;
constexpr GLenum kMatrixIndexArray = 0x8844, kWeightArray = 0x86AD;
constexpr GLenum kMaxVertexUnits = 0x86A4, kMaxPaletteMatrices = 0x8842;

// The pieces of ES 1.1 state a guest reads back, which ES 2.0's glGetIntegerv
// and glGetFloatv have never heard of. Every one of them is state this file
// already keeps in order to build a draw out of it, so the answer is a lookup
// and the driver is never asked -- which matters because being asked is how it
// raises GL_INVALID_ENUM, and an error a guest did not cause is one it reads as
// its own. A guest may ask for GL_MATRIX_MODE eighteen times a second.
constexpr GLenum kMatrixModeQuery = 0x0BA0;
constexpr GLenum kModelviewMatrix = 0x0BA6, kProjectionMatrix = 0x0BA7,
                 kTextureMatrixQuery = 0x0BA8;
constexpr GLenum kMaxLights = 0x0D31, kMaxClipPlanes = 0x0D32;
constexpr GLenum kMaxModelviewStack = 0x0D36, kMaxProjectionStack = 0x0D38,
                 kMaxTextureStack = 0x0D39;
// What a push past a stack's depth and a pop of its last matrix raise. ES 2.0
// has no matrix stacks, and its header names neither.
constexpr GLenum kStackOverflow = 0x0503, kStackUnderflow = 0x0504;
constexpr GLenum kMaxTextureUnits = 0x84E2;
// GL_CLIENT_ACTIVE_TEXTURE, and how many GL_TEXTUREi names there are at all:
// a selector outside them is GL_INVALID_ENUM and selects nothing.
constexpr GLenum kClientActiveTexture = 0x84E1;
constexpr int kTextureEnums = 32;
constexpr GLenum kCurrentColor = 0x0B00;
// GL_BLEND_DST and GL_BLEND_SRC: ES 1.1 has one pair of blend factors and
// these are the names it reads them back by. ES 2.0 split the pair into colour
// and alpha and dropped the two names, so its driver raises GL_INVALID_ENUM
// and the stand-in for it answers a zero -- and a guest that saves the factors
// by these names around a draw of its own puts back glBlendFunc(GL_ZERO,
// GL_ZERO), after which nothing it draws is seen. glBlendFunc sets colour and
// alpha alike, so the colour pair is the pair ES 1.1 would have named.
constexpr GLenum kBlendDstQuery = 0x0BE0, kBlendSrcQuery = 0x0BE1;
// ES 1.1's names for the blend's factors, as the backend has them: the ones ES
// 2.0 kept, the colour's.
constexpr GLenum blendFactorName(GLenum pname) {
    return pname == kBlendSrcQuery ? GL_BLEND_SRC_RGB : pname == kBlendDstQuery ? GL_BLEND_DST_RGB : pname;
}
constexpr GLenum kAlphaTestFunc = 0x0BC1, kAlphaTestRef = 0x0BC2;
// Fog: the switch, its five parameters and the three modes. GL_EXP is 0x0800
// and GL_EXP2 0x0801, which are also GL_FUNC_ADD's neighbours in another
// namespace -- the shader compares against the mode the guest passed and
// nothing else reaches it, so the collision costs nothing here.
constexpr GLenum kFog = 0x0B60;
// Lighting: the master switch, the eight lights, the light and material
// parameters, the light model and the two normal treatments.
constexpr GLenum kLighting = 0x0B50;
// The two scale factors of the texture environment. GL_ALPHA_SCALE is one of
// the pipeline's oldest enums and sits nowhere near the combiner's own block.
constexpr GLenum kRgbScale = 0x8573, kAlphaScale = 0x0D1C;
constexpr GLenum kLight0 = 0x4000;
constexpr GLenum kAmbient = 0x1200, kDiffuse = 0x1201, kSpecular = 0x1202,
                 kPosition = 0x1203, kSpotDirection = 0x1204,
                 kSpotExponent = 0x1205, kSpotCutoff = 0x1206,
                 kConstantAtten = 0x1207, kLinearAtten = 0x1208,
                 kQuadraticAtten = 0x1209;
constexpr GLenum kEmission = 0x1600, kShininess = 0x1601,
                 kAmbientAndDiffuse = 0x1602;
constexpr GLenum kLightModelAmbient = 0x0B53, kLightModelTwoSide = 0x0B52;
constexpr GLenum kColorMaterial = 0x0B57, kNormalize = 0x0BA1,
                 kRescaleNormal = 0x803A;
constexpr GLenum kFogDensity = 0x0B62, kFogStart = 0x0B63, kFogEnd = 0x0B64,
                 kFogMode = 0x0B65, kFogColor = 0x0B66;

// Every capability glEnable/glDisable/glIsEnabled accepts in ES 2.0. The list
// is the whole of it -- the specification names nine and no extension these
// guests link against adds a tenth -- so anything absent from it is an ES 1.1
// switch that the driver answers with GL_INVALID_ENUM and nothing else.
//
// Written as a closed set rather than as one more `if` beside the four the shim
// records, because a shim that forwards whatever it does not recognise is wrong
// once per enum the fixed-function pipeline had. It had a lot: lighting, the
// eight lights, fog, colour material, the two normal rescales, point and line
// smoothing, the logic op, point sprites, cube maps, texture coordinate
// generation. Answering them one crash at a time never converges -- and the
// crash is far from the call, because a GL error is sticky and is read by
// whoever calls glGetError next.
//
// A guest that disables GL_LIGHTING and GL_LIGHT0 at the top of every frame has
// the driver raise GL_INVALID_ENUM twice a frame, and a texture loader that
// does glGenTextures / glGetError and treats anything non-zero as its own
// failure asserts on the first texture it loads after that, stopping the game
// thread. Under the Metal backend the same calls are silently ignored, so this
// is an OpenGL-ES-renderer-only failure.
bool isES2Capability(GLenum c) {
    switch (c) {
        case GL_BLEND:
        case GL_CULL_FACE:
        case GL_DEPTH_TEST:
        case GL_DITHER:
        case GL_POLYGON_OFFSET_FILL:
        case GL_SAMPLE_ALPHA_TO_COVERAGE:
        case GL_SAMPLE_COVERAGE:
        case GL_SCISSOR_TEST:
        case GL_STENCIL_TEST:
            return true;
        default:
            return false;
    }
}

// Whether a capability is one some context of an iPhone had a switch for:
// ES 2.0's nine above, ES 1.1's -- the fixed-function pipeline's, the
// extensions' it named (point sprites, the matrix palette, cube maps, texture
// coordinate generation) -- and ES 3.0's two. The bridge records or drops
// those; anything else names no switch at all, and the device answered it
// GL_INVALID_ENUM (glEnable(0x1234)). The ES 1.1 ones stay quiet in an ES 2.0
// context as well, as isES2Capability says why.
bool isKnownCapability(GLenum c) {
    if (isES2Capability(c)) return true;
    if (c >= 0x3000 && c <= 0x3005) return true;  // GL_CLIP_PLANE0..5
    if (c >= 0x4000 && c <= 0x4007) return true;  // GL_LIGHT0..7
    switch (c) {
        case 0x0B10:  // GL_POINT_SMOOTH
        case 0x0B20:  // GL_LINE_SMOOTH
        case 0x0B50:  // GL_LIGHTING
        case 0x0B57:  // GL_COLOR_MATERIAL
        case 0x0B60:  // GL_FOG
        case 0x0BA1:  // GL_NORMALIZE
        case 0x0BC0:  // GL_ALPHA_TEST
        case 0x0BF2:  // GL_COLOR_LOGIC_OP
        case 0x0DE1:  // GL_TEXTURE_2D
        case 0x803A:  // GL_RESCALE_NORMAL
        case 0x809D:  // GL_MULTISAMPLE
        case 0x809F:  // GL_SAMPLE_ALPHA_TO_ONE
        case 0x8513:  // GL_TEXTURE_CUBE_MAP_OES
        case 0x8840:  // GL_MATRIX_PALETTE_OES
        case 0x8861:  // GL_POINT_SPRITE_OES
        case 0x8D60:  // GL_TEXTURE_GEN_STR_OES
        case 0x8C89:  // GL_RASTERIZER_DISCARD
        case 0x8D69:  // GL_PRIMITIVE_RESTART_FIXED_INDEX
            return true;
        default:
            return false;
    }
}

// Column-major, so element (row r, column c) is m[4 * c + r]. ES 1.1 hands its
// matrices to the driver in that order and glUniformMatrix4fv reads them back
// in it, which is the one thing about this translation that costs nothing.
void matIdentity(float* m) {
    memset(m, 0, 16 * sizeof(float));
    m[0] = m[5] = m[10] = m[15] = 1.0f;
}

// out = a * b, tolerating out aliasing either operand. Every fixed-function
// transform arrives as `b`: it is meant to reach the vertex before whatever the
// stack already held, and on the right is where that puts it.
void matMul(const float* a, const float* b, float* out) {
    float r[16];
    for (int c = 0; c < 4; ++c) {
        for (int i = 0; i < 4; ++i) {
            float s = 0.0f;
            for (int k = 0; k < 4; ++k) s += a[4 * k + i] * b[4 * c + k];
            r[4 * c + i] = s;
        }
    }
    memcpy(out, r, sizeof r);
}

// A flat projection spanning exactly w across and h up -- what glOrthof makes
// of l..l+w and b..b+h, either way up -- with no turn or perspective in it.
static bool orthoSpanning(const float* p, float w, float h) {
    if (w <= 0 || h <= 0) return false;
    for (int i : {1, 2, 3, 4, 6, 7, 8, 9, 11})
        if (fabsf(p[i]) > 1e-6f) return false;
    if (fabsf(p[15] - 1.0f) > 1e-6f) return false;
    const auto close = [](float a, float b) { return fabsf(a - b) <= 1e-4f * b; };
    return close(fabsf(p[0]), 2.0f / w) && close(fabsf(p[5]), 2.0f / h);
}

// The name a shader's source gives the first thing it declares as `storage`
// `type` -- "varying" "vec2", "uniform" "sampler2D" -- with a precision
// qualifier or none, or "" where it declares no such thing. Comments are
// passed over. IOS32_SHADER's arms sample and paint with the names a guest's
// own fragment shader declares, whatever its author called them.
std::string firstDeclared(const std::string& source, const char* storage, const char* type) {
    std::vector<std::string> words;
    for (size_t i = 0; i < source.size();) {
        const char c = source[i];
        if (c == '/' && i + 1 < source.size() && source[i + 1] == '/') {
            const size_t end = source.find('\n', i);
            i = end == std::string::npos ? source.size() : end;
        } else if (c == '/' && i + 1 < source.size() && source[i + 1] == '*') {
            const size_t end = source.find("*/", i + 2);
            i = end == std::string::npos ? source.size() : end + 2;
        } else if (isalpha(static_cast<unsigned char>(c)) || c == '_') {
            size_t end = i;
            while (end < source.size() && (isalnum(static_cast<unsigned char>(source[end])) || source[end] == '_'))
                ++end;
            words.push_back(source.substr(i, end - i));
            i = end;
        } else {
            if (!isspace(static_cast<unsigned char>(c))) words.emplace_back(1, c);
            ++i;
        }
    }
    for (size_t w = 0; w + 2 < words.size(); ++w) {
        if (words[w] != storage) continue;
        size_t t = w + 1;
        if (words[t] == "lowp" || words[t] == "mediump" || words[t] == "highp") ++t;
        if (t + 1 < words.size() && words[t] == type) {
            const std::string& name = words[t + 1];
            if (isalpha(static_cast<unsigned char>(name[0])) || name[0] == '_') return name;
        }
    }
    return {};
}

}  // namespace

Es1Switches GlesBridge::es1Switches() const {
    Es1Switches s;
    for (int i = 0; i < 8; ++i) s.array_on[i] = ff_.array_on[i];
    s.client_unit = ff_.client_unit;
    s.active_unit = ff_.active_unit;
    for (int u = 0; u <= FixedFunction::kTexUnits && u < 3; ++u)
        s.texture_2d[u] = ff_.unit[u].enabled;
    s.alpha_test = ff_.alpha_test;
    s.fog = ff_.fog_on;
    s.lighting = ff_.lighting_on;
    s.color_material = ff_.color_material;
    s.normalize = ff_.normalize;
    s.rescale_normal = ff_.rescale_normal;
    s.palette = ff_.palette_on;
    s.point_sprite = ff_.point_sprite_on;
    for (int i = 0; i < FixedFunction::kLights && i < 8; ++i) s.light[i] = ff_.light_on[i];
    for (int i = 0; i < FixedFunction::kClipPlanes && i < 6; ++i) s.clip[i] = ff_.clip_on[i];
    return s;
}

void GlesBridge::es1Arrays(Es1Array out[8]) const {
    for (int i = 0; i < 8; ++i) {
        const ClientArray& a = array_[i];
        out[i] = {a.given, a.stride, a.size, a.type, a.buffer, a.set};
    }
}

// Puts the stacks somewhere a draw can survive, which zeroed memory is not: a
// projection of all zeros collapses every vertex onto the origin, and that
// looks exactly like geometry the guest never sent.
// The one live bridge, for the drawable swizzle in objc_bridge.mm. A process
// has one GL bridge and no way to reach it from there but this.
static GlesBridge* g_gles_for_forget = nullptr;
void ios32NoteGlesBridge(GlesBridge* b) { g_gles_for_forget = b; }
void ios32ForgetFixedFunction(const void* context) {
    if (g_gles_for_forget) g_gles_for_forget->ffForget(context);
}

// The texture of a CoreVideo OpenGL ES texture cache, on the Metal backend.
//
// The real cache makes a texture whose storage *is* the pixel buffer, and it
// does that inside an EAGLContext: handed one of Metal's contexts it answers
// "not a valid sharegroup" and -6662. What stands in is an ordinary texture of
// the same size and format, filled from the buffer as it is now. A buffer the
// guest fills and then samples -- a camera frame -- reads the same either way.
// One the guest renders into and then reads back from the buffer -- a video
// recorder -- records blank frames, and the guest it is recording still draws.
//
// Everyplay is the case: it asserts on the cache in -allocVideoBuffers, on its
// own queue, with its own context current, so a guest that carried it was left
// drawing through nothing and every draw failed with GL_INVALID_OPERATION.
//
// What the guest has let go of is deleted the next time a texture is made,
// which is a moment a context is current and the renderer is ours; see
// cacheTextureReleased.
//
// Except where the buffer has an IOSurface and one plane of 32BGRA or 32RGBA,
// which is what a recorder's buffer is: there the texture is the buffer, as
// the real cache's is, and a frame drawn into it is in the buffer when the
// guest appends the buffer to its movie. Copied once, a recorder's frames
// were whatever the buffer held when the texture was made.
namespace {
std::mutex g_cache_doomed_lock;
std::vector<uint32_t> g_cache_doomed;
// The pixel buffers a texture is a view of, by texture name.
std::unordered_map<uint32_t, void*> g_cache_views;
}  // namespace

void cacheTextureReleased(uint32_t name) {
    if (!name) return;
    std::lock_guard<std::mutex> held(g_cache_doomed_lock);
    g_cache_doomed.push_back(name);
    g_cache_views.erase(name);
}

void cachePixelBufferWillBeRead(void* pixel_buffer) {
    if (!pixel_buffer) return;
    {
        std::lock_guard<std::mutex> held(g_cache_doomed_lock);
        bool viewed = false;
        for (const auto& [name, pb] : g_cache_views) viewed |= pb == pixel_buffer;
        if (!viewed) return;
    }
    GlLock gl_lock;
    metalGlCommitDrawn();
}

uint32_t cacheTextureFromPixelBuffer(void* pixel_buffer, uint32_t target, int32_t internal,
                                     int32_t width, int32_t height, uint32_t format,
                                     uint32_t type, uint32_t plane) {
    CVPixelBufferRef pb = static_cast<CVPixelBufferRef>(pixel_buffer);
    if (!pb || width <= 0 || height <= 0) return 0;
    if (target != GL_TEXTURE_2D) return 0;
    // Bytes per texel for the unsigned-byte formats a cache was ever asked
    // for: BGRA and RGBA frames, and the luminance and two-channel planes of
    // a bi-planar YUV buffer.
    uint32_t texel = 0;
    if (type == GL_UNSIGNED_BYTE) {
        switch (format) {
            case GL_RGBA:
            case GL_BGRA_EXT: texel = 4; break;
            case GL_LUMINANCE_ALPHA:
            case GL_RG_EXT: texel = 2; break;
            case GL_LUMINANCE:
            case GL_ALPHA:
            case GL_RED_EXT: texel = 1; break;
            default: break;
        }
    }
    if (!texel) return 0;

    GlLock gl_lock;
    {
        std::vector<uint32_t> doomed;
        {
            std::lock_guard<std::mutex> held(g_cache_doomed_lock);
            doomed.swap(g_cache_doomed);
        }
        if (!doomed.empty())
            glDeleteTextures(static_cast<GLsizei>(doomed.size()), doomed.data());
    }

    // A view of the buffer itself where it can be one; see above.
    if (plane == 0 && texel == 4) {
        GLint was = 0;
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &was);
        GLuint name = 0;
        glGenTextures(1, &name);
        if (name) {
            glBindTexture(GL_TEXTURE_2D, name);
            if (metalGlTextureFromPixelBuffer(name, pb)) {
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(was));
                std::lock_guard<std::mutex> held(g_cache_doomed_lock);
                g_cache_views[name] = pb;
                return name;
            }
            glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(was));
            glDeleteTextures(1, &name);
        }
    }

    // The buffer's rows as they are, packed to the width GL reads: ES 2.0 has
    // no GL_UNPACK_ROW_LENGTH, and a buffer's rows are padded to its own
    // alignment.
    std::vector<uint8_t> packed;
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        const bool planar = CVPixelBufferIsPlanar(pb);
        const uint8_t* base = static_cast<const uint8_t*>(
            planar ? CVPixelBufferGetBaseAddressOfPlane(pb, plane) : CVPixelBufferGetBaseAddress(pb));
        const size_t stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                                     : CVPixelBufferGetBytesPerRow(pb);
        const size_t rows = planar ? CVPixelBufferGetHeightOfPlane(pb, plane)
                                   : CVPixelBufferGetHeight(pb);
        const size_t row = static_cast<size_t>(width) * texel;
        if (base && stride >= row && rows >= static_cast<size_t>(height)) {
            packed.resize(row * static_cast<size_t>(height));
            for (int32_t y = 0; y < height; ++y)
                memcpy(packed.data() + row * y, base + stride * y, row);
        }
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    }

    GLint was = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &was);
    GLuint name = 0;
    glGenTextures(1, &name);
    if (!name) return 0;
    glBindTexture(GL_TEXTURE_2D, name);
    glTexImage2D(GL_TEXTURE_2D, 0, internal, width, height, 0, format, type,
                 packed.empty() ? nullptr : packed.data());
    // What a texture from the cache is complete with: no mipmaps, and edges
    // clamped, which a buffer of any size needs under ES 2.0.
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(was));
    return name;
}

void GlesBridge::forgetMapping(GuestHeap& heap, uint32_t buffer) {
    auto it = mapped_.find(buffer);
    if (it == mapped_.end()) return;
    heap.free(it->second.guest);
    mapped_.erase(it);
}

void GlesBridge::ffBegin() {
    // Noted here rather than at construction: this is the first thing any GL
    // path reaches, and it is the only place the one live bridge is known
    // without threading a pointer through the ObjC side. See
    // ios32ForgetFixedFunction.
    ios32NoteGlesBridge(this);
    if (ff_.started) return;
    ff_.started = true;
    for (auto& stack : ff_.stack)
        for (auto& m : stack) matIdentity(m);
    for (auto& m : ff_.palette) matIdentity(m);
}

bool GlesBridge::ffHere() const { return ff_.started || metalGlContextAPI() < 2; }

bool* GlesBridge::ffUndrawn(unsigned cap) {
    switch (cap) {
        case 0x0B10: return &ff_.point_smooth;
        case 0x0B20: return &ff_.line_smooth;
        case 0x0BF2: return &ff_.logic_op_on;
        case 0x809D: return &ff_.multisample;
        case 0x809F: return &ff_.alpha_to_one;
        default: return nullptr;
    }
}

int GlesBridge::ffState(unsigned pname, float out[16], bool* fraction) {
    *fraction = false;
    if (!ffHere()) return 0;
    const auto one = [&](float v) {
        *out = v;
        return 1;
    };
    const auto colour = [&](const float* v, int n) {
        memcpy(out, v, n * sizeof(float));
        *fraction = true;
        return n;
    };
    const auto matrix = [&](int stack) {
        ffBegin();
        memcpy(out, ff_.stack[stack][ff_.top[stack]], 16 * sizeof(float));
        return 16;
    };
    // GL_TEXTURE's stack is the active unit's, the one glLoadMatrixf writes.
    const int texture = FixedFunction::kTexStack0 + ff_.active_unit;
    switch (pname) {
        case kCurrentColor: return colour(ff_.color, 4);
        case 0x0B02: return colour(ff_.normal, 3);  // GL_CURRENT_NORMAL
        case 0x0B03:                                // GL_CURRENT_TEXTURE_COORDS
            memcpy(out, ff_.texcoord[std::min(ff_.active_unit, FixedFunction::kTexUnits - 1)],
                   4 * sizeof(float));
            return 4;
        case 0x0B11: return one(ff_.point_size);
        case 0x8126: return one(ff_.point_min);
        case 0x8127: return one(ff_.point_max);
        case 0x8128: return one(ff_.point_fade);
        case 0x8129:
            memcpy(out, ff_.point_atten, 3 * sizeof(float));
            return 3;
        case kLightModelTwoSide: return one(ff_.light_two_side);
        case kLightModelAmbient: return colour(ff_.scene_ambient, 4);
        case 0x0B54: return one(ff_.shade_model);
        case kFogDensity: return one(ff_.fog_density);
        case kFogStart: return one(ff_.fog_start);
        case kFogEnd: return one(ff_.fog_end);
        case kFogMode: return one(ff_.fog_mode);
        case kFogColor: return colour(ff_.fog_color, 4);
        case kMatrixModeQuery: return one(ff_.palette_mode ? kMatrixPalette : kModelview + ff_.mode);
        case 0x0BA3: return one(ff_.top[0] + 1);  // the depths of the three stacks
        case 0x0BA4: return one(ff_.top[1] + 1);
        case 0x0BA5: return one(ff_.top[texture] + 1);
        case kModelviewMatrix: return matrix(0);
        case kProjectionMatrix: return matrix(1);
        case kTextureMatrixQuery: return matrix(texture);
        case kAlphaTestFunc: return one(ff_.alpha_func);
        case kAlphaTestRef: return colour(&ff_.alpha_ref, 1);
        case 0x0BF0: return one(ff_.logic_op);
        case 0x0C50:
        case 0x0C51:
        case 0x0C52: return one(ff_.hint[pname - 0x0C50]);
        case 0x0C54: return one(ff_.hint[3]);
        // The limits are the ones this shim honours, not the ones a device
        // would have advertised.
        case kMaxLights: return one(FixedFunction::kLights);
        case kMaxClipPlanes: return one(FixedFunction::kClipPlanes);
        case kMaxModelviewStack: return one(FixedFunction::kModelviewDepth);
        case kMaxProjectionStack: return one(FixedFunction::kProjectionDepth);
        case kMaxTextureStack: return one(FixedFunction::kTextureDepth);
        case kMaxTextureUnits: return one(FixedFunction::kTexUnits);
        case kMaxVertexUnits: return one(FixedFunction::kUnits);
        case kMaxPaletteMatrices: return one(FixedFunction::kPalette);
        case 0x8843: return one(ff_.palette_at);
        case kClientActiveTexture: return one(GL_TEXTURE0 + ff_.client_unit);
        default: break;
    }
    // The switches, glIsEnabled's own answer, and what each client array was
    // described as.
    if (const bool* on = ffUndrawn(pname)) return one(*on);
    if (const int on = es1Enabled(es1Switches(), pname); on >= 0) return one(on);
    Es1Array arrays[8];
    es1Arrays(arrays);
    uint32_t v = 0;
    if (!es1PointerName(pname) && es1ArrayQuery(arrays, ff_.client_unit, pname, &v))
        return one(static_cast<float>(v));
    return 0;
}

void GlesBridge::ffSwapVertexArrays(uint32_t bound) {
    if (bound == ff_.vao) return;
    // A context that has drawn nothing the fixed-function way has no client
    // arrays to keep -- an ES 2.0 guest binds an object a draw -- and every
    // object's are the empty ones it starts with.
    if (!ff_.started) {
        ff_.vao = bound;
        return;
    }
    FixedFunction::VertexArrayObject& was = ff_.vaos[ff_.vao];
    for (int i = 0; i < 8; ++i) {
        was.array_on[i] = ff_.array_on[i];
        was.array[i] = array_[i];
    }
    // An object never bound before has every array off and undescribed, as a
    // new one is.
    const FixedFunction::VertexArrayObject& now = ff_.vaos[bound];
    for (int i = 0; i < 8; ++i) {
        ff_.array_on[i] = now.array_on[i];
        array_[i] = now.array[i];
    }
    ff_.vao = bound;
}

void GlesBridge::ffForget(const void* context) {
    ff_saved_.erase(context);
    if (ff_owner_known_ && ff_owner_ == context) ffReset();
}

// The context whose state the next call means: the guest identity's own under
// Metal, whose contexts are not EAGLContexts, and the thread's under the
// OpenGL ES backend.
static const void* ffCurrentContext() {
    if (metalGlActive()) return metalGlCurrentContext();
    return (__bridge const void*)[EAGLContext currentContext];
}

void GlesBridge::ffFollowContext() {
    const void* now = ffCurrentContext();
    if (ff_owner_known_ && now == ff_owner_) return;
    if (ff_owner_known_) ff_saved_[ff_owner_] = ff_;
    auto it = ff_saved_.find(now);
    if (it != ff_saved_.end()) {
        ff_ = it->second;
        ff_saved_.erase(it);
    } else {
        ffReset();
    }
    ff_owner_ = now;
    ff_owner_known_ = true;
}


void GlesBridge::ffPostMultiply(const float* m) {
    float* top = ffTop();
    matMul(top, m, top);
}

bool GlesBridge::ffProgram(int variant) {
    // Both the programs and the refusals are the current context's, so a
    // context the guest made after this one has neither.
    void* ctx = (__bridge void*)[EAGLContext currentContext];
    if (ctx != ff_.context) {
        ff_.context = ctx;
        for (int i = 0; i < FixedFunction::kVariants; ++i) {
            ff_.program[i] = 0;
            ff_.refused[i] = false;
        }
    }
    if (ff_.program[variant]) return true;
    if (ff_.refused[variant]) return false;
    // One bit says there is a texture unit and one more says there are two.
    // The environment left the variant when it became uniforms, which is
    // what made room for the second unit rather than costing it.
    const int units = (variant & 1) ? ((variant & 4) ? 2 : 1) : 0;
    bool per_vertex_color = (variant & 2) != 0;
    bool skinned = (variant & 8) != 0;
    bool alpha_test = (variant & 16) != 0;
    bool clipped = (variant & 32) != 0;
    bool fogged = (variant & 64) != 0;
    bool lit = (variant & 128) != 0;
    // Where a lit draw's material comes from: the vertex colour, under
    // GL_COLOR_MATERIAL, or the material uniforms. A variant bit of its own,
    // set only for a lit draw because nothing else reads it. It was compared
    // against what the table had been built under and the whole table thrown
    // away when the two differed, on the reading that a guest sets it once at
    // start-up -- and Unity's ES 1.1 renderer sets it per draw. A guest that
    // turned it on and off thirty times a frame was given two new programs, two
    // new Metal pipelines and a leaked pair of shaders every frame: 1,974
    // pipelines after 980 frames.
    const bool color_material = (variant & 256) != 0;
    // A GL_POINTS draw under GL_POINT_SPRITE_OES whose unit zero replaces its
    // coordinate, and one whose points carry their own sizes. See ffBind.
    const bool sprite0 = (variant & 512) != 0;
    const bool size_array = (variant & 1024) != 0;
    const bool flat = (variant & 4096) != 0;
    // Whether the normal is renormalised is not a variant bit: it is the
    // u_normalise uniform, set on every bind.
    std::string vs =
        ffVertexSource(units, per_vertex_color,
                       skinned ? FixedFunction::kPalette : 0, clipped, fogged, lit,
                       color_material, size_array, flat);
    std::string fs = ffFragmentSource(units > 0, per_vertex_color, units, alpha_test,
                                      clipped, fogged, lit, sprite0, flat);
    GLuint stage[2] = {glCreateShader(GL_VERTEX_SHADER),
                       glCreateShader(GL_FRAGMENT_SHADER)};
    const std::string* src[2] = {&vs, &fs};
    for (int i = 0; i < 2; ++i) {
        const GLchar* text = src[i]->c_str();
        glShaderSource(stage[i], 1, &text, nullptr);
        glCompileShader(stage[i]);
        GLint ok = GL_FALSE;
        glGetShaderiv(stage[i], GL_COMPILE_STATUS, &ok);
        if (ok) continue;
        GLint len = 0;
        glGetShaderiv(stage[i], GL_INFO_LOG_LENGTH, &len);
        std::string log(len > 0 ? len : 1, '\0');
        if (len > 0) glGetShaderInfoLog(stage[i], len, nullptr, &log[0]);
        NSLog(@"ios32: fixed-function %s shader (variant %d) will not compile: %s\n%s",
              i ? "fragment" : "vertex", variant, log.c_str(), src[i]->c_str());
        ff_.refused[variant] = true;
        return false;
    }
    GLuint prog = glCreateProgram();
    glAttachShader(prog, stage[0]);
    glAttachShader(prog, stage[1]);
    // The slots are the same in every variant so that glEnableClientState and
    // the gl*Pointer calls can name one without knowing which variant a later
    // draw will settle on. Binding a name the variant does not declare is
    // allowed and ignored.
    glBindAttribLocation(prog, 0, "a_position");
    // Except the one unit's coordinates in the variant that draws with unit
    // one alone, which are unit one's array: attribute six. See ffBind.
    const bool unit1_alone = (variant & 2048) != 0;
    glBindAttribLocation(prog, unit1_alone ? 6 : 1, "a_texcoord");
    if (!unit1_alone) glBindAttribLocation(prog, 6, "a_texcoord1");
    glBindAttribLocation(prog, 2, "a_color");
    glBindAttribLocation(prog, 3, "a_index");
    glBindAttribLocation(prog, 4, "a_weight");
    glBindAttribLocation(prog, 5, "a_normal");
    glBindAttribLocation(prog, 7, "a_point_size");
    glLinkProgram(prog);
    GLint ok = GL_FALSE;
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        GLint len = 0;
        glGetProgramiv(prog, GL_INFO_LOG_LENGTH, &len);
        std::string log(len > 0 ? len : 1, '\0');
        if (len > 0) glGetProgramInfoLog(prog, len, nullptr, &log[0]);
        NSLog(@"ios32: fixed-function program (variant %d) will not link: %s", variant,
              log.c_str());
        ff_.refused[variant] = true;
        return false;
    }
    ff_.program[variant] = prog;
    ff_.u_mvp[variant] = glGetUniformLocation(prog, "u_mvp");
    ff_.u_rgb[variant] = glGetUniformLocation(prog, "u_rgb");
    ff_.u_alpha[variant] = glGetUniformLocation(prog, "u_alpha");
    ff_.u_texture[variant] = glGetUniformLocation(prog, "u_texture");
    ff_.u_palette[variant] = glGetUniformLocation(prog, "u_palette");
    ff_.u_env_scale[variant] = glGetUniformLocation(prog, "u_env_scale");
    ff_.u_alpha_func[variant] = glGetUniformLocation(prog, "u_alpha_func");
    ff_.u_alpha_ref[variant] = glGetUniformLocation(prog, "u_alpha_ref");
    ff_.u_texmtx[variant] = glGetUniformLocation(prog, "u_texmtx");
    ff_.u_point_size[variant] = glGetUniformLocation(prog, "u_point_size");
    ff_.u_point_range[variant] = glGetUniformLocation(prog, "u_point_range");
    NSLog(@"ios32: fixed-function variant %d (%s, %s colour, %s%s%s%s%s%s%s) is program %u",
          variant,
          units == 0 ? "untextured"
                     : unit1_alone ? "unit one alone" : units == 1 ? "one unit" : "two units",
          per_vertex_color ? "per-vertex" : "flat",
          skinned ? "skinned" : "rigid", alpha_test ? ", alpha-tested" : "",
          clipped ? ", clipped" : "", fogged ? ", fogged" : "",
          sprite0 ? ", point sprite" : "", size_array ? ", sized per point" : "",
          flat ? ", one colour a primitive" : "", prog);
    return true;
}

bool GlesBridge::ffBind() {
    // Texturing needs both halves of the guest's intent: the unit switched on
    // and coordinates to sample with. Either alone samples nothing useful, and
    // a variant chosen on one of them would read an attribute the guest is not
    // filling.
    //
    // A point sprite is the exception: under GL_POINT_SPRITE_OES with
    // GL_COORD_REPLACE_OES on unit zero, a GL_POINTS draw is textured across
    // each point by coordinates the rasteriser makes, and the array is not
    // read at all. cocos2d's CCParticleSystemPoint switches
    // GL_TEXTURE_COORD_ARRAY off around exactly that draw, so a rule that
    // insisted on the array drew every particle as an untextured dot.
    const bool sprite0 =
        ff_.point_sprite_on && ff_.drawing_points && ff_.unit[0].coord_replace;
    bool textured = ff_.unit[0].enabled && (ff_.array_on[1] || sprite0);
    // And an image to sample. ES 2.0 answers a draw that names an incomplete
    // texture with opaque black; ES 1.1 switches texturing off for that unit
    // and lets the fragment keep its own colour, which is not the same picture
    // at all -- multiplying by black erases the draw. A guest that uploads each
    // frame of a film into a fresh texture and deletes the last one always has,
    // between the two, a bound name with no image behind it, and every draw
    // that samples it then comes out black.
    //
    // Which rule applies is a fact about the guest, not about the backend. This
    // used to ask metalGlActive() first and metal_gl's texture table second,
    // which made the rule Metal-only -- choosing OpenGL ES in the launcher's
    // settings brought the black draws straight back, because the driver is an
    // ES 2.0 driver running the ES 2.0 shaders this shim generates and answers
    // an incomplete texture the ES 2.0 way. The differential harness measures
    // exactly that as `ff-texture-incomplete`: 2304 pixels of a yellow quad
    // that the driver drew black.
    //
    // The guard was there because metal_gl only recorded a texture's image when
    // Metal was the one storing it, so without it every textured ES 1.1 draw on
    // the OpenGL ES backend would have been told its texture was incomplete.
    // The answer is not a better guard but a record that is kept in both arms:
    // gl_dispatch.h sends every GL entry point through ios32_gl*, so that is
    // the one layer every upload passes whichever backend is underneath, and
    // whether a name has an image is now noted there before the call is
    // forwarded. See metalGlUnitTextureHasImage.
    //
    // Unit 0's texture, by number: the unit this draw samples, not the one
    // glActiveTexture last selected. A guest that keeps its units as a stack
    // draws with the unit above its texture active, and the active unit's
    // answer -- nothing bound -- took every draw's texture away.
    if (textured && !metalGlUnitTextureHasImage(0)) textured = false;
    // The palette replaces the modelview matrix rather than joining it, so a
    // draw is skinned only when the guest asked for that and then filled both
    // of the arrays that say which matrices each vertex wants and how much of
    // each. Either one alone would leave the shader reading an array the guest
    // is not supplying.
    bool skinned = ff_.palette_on && ff_.array_on[3] && ff_.array_on[4];
    // GL_ALWAYS is the default and is what a guest that never enabled the
    // test would be asking for; a shader with the comparison compiled into it
    // would then discard nothing at the cost of a branch per fragment, so it
    // is not asked for at all.
    const bool alpha_test = ff_.alpha_test && ff_.alpha_func != kAlphaAlways;
    // Lighting needs the switch and something to light with. A normal is the
    // one input GL supplies a default for -- glNormal3f's, +z until the guest
    // says otherwise -- so a lit draw with GL_NORMAL_ARRAY off is legal and
    // common: a guest lighting flat geometry sets one normal and never sends
    // an array at all. What the shim cannot do is read an array the guest has
    // not enabled, which is what array_on[5] decides below.
    const bool lit = ff_.lighting_on;
    int clip_on = 0;
    for (int i = 0; i < FixedFunction::kClipPlanes; ++i)
        if (ff_.clip_on[i]) clip_on |= 1 << i;
    // A second unit counts only when it has both a texture and coordinates
    // of its own; a guest that enables GL_TEXTURE_2D on unit one and sends
    // it no array is asking for nothing to be sampled.
    // IOS32_NOUNIT1=1 answers as this did before the second unit existed: one
    // unit, whatever the guest set up on the other. Kept because a second unit
    // changes which shader every textured draw in the process runs, and "did
    // this stop drawing that" is a question only a run that can be compared
    // with itself answers. It is not a fix -- a guest that layers two textures
    // loses the second -- it is the control.
    static const bool no_unit1 = [] {
        const char* v = getenv("IOS32_NOUNIT1");
        return v && *v && strcmp(v, "0") != 0;
    }();
    const bool two_units =
        !no_unit1 && textured && ff_.unit[1].enabled && ff_.array_on[6];
    // Unit one alone. ES 1.1 runs the fragment's colour through each enabled
    // unit in turn and a unit that is off passes it on untouched, so a draw
    // with GL_TEXTURE_2D off on unit zero and on on unit one is textured, by
    // unit one's image, coordinates, texture matrix and environment, with the
    // primary colour as its GL_PREVIOUS. An engine that keeps its icons'
    // texture on the second unit draws them exactly so. The rule above took
    // unit zero for the whole of "textured", and such a draw went out in the
    // untextured variant: flat white squares where the icons are.
    //
    // It is drawn as the one-unit variant with unit one in unit zero's place
    // -- the same shader, and one bit more so that the program binds
    // a_texcoord to attribute six, where unit one's array is; ffProgram reads
    // the bit. The uniforms below are filled from `first`, the unit the
    // shader's only unit stands for. Only where unit zero reads nothing by
    // the rule above, and where unit one has an image: with none it is off
    // too, as unit zero is. A point sprite's coordinate replacement is unit
    // zero's business and stays there.
    const bool unit1_alone = !no_unit1 && !textured && ff_.unit[1].enabled &&
                             ff_.array_on[6] && metalGlUnitTextureHasImage(1);
    const int first = unit1_alone ? 1 : 0;
    const bool drawn_textured = textured || unit1_alone;
    // One colour a primitive, where its vertices can have more than one. A
    // point is its one vertex's, and the driver's ES 2.0 cannot be asked.
    const bool flat = ff_.shade_model == 0x1D00 && (ff_.array_on[2] || lit) && !ff_.drawing_points && metalGlActive();
    int variant = (drawn_textured ? 1 : 0) | (unit1_alone ? 2048 : 0) |
                  (ff_.array_on[2] ? 2 : 0) |
                  (two_units ? 4 : 0) | (skinned ? 8 : 0) |
                  (alpha_test ? 16 : 0) | (clip_on ? 32 : 0) |
                  (ff_.fog_on ? 64 : 0) | (lit ? 128 : 0) |
                  (lit && ff_.color_material ? 256 : 0) |
                  (textured && sprite0 ? 512 : 0) |
                  (ff_.drawing_points && ff_.array_on[7] ? 1024 : 0) | (flat ? 4096 : 0);
    if (!ffProgram(variant)) return false;
    glUseProgram(ff_.program[variant]);
    // The product is formed here rather than as the guest builds each stack,
    // because a push and a pop between two draws change one factor without
    // touching the other. A skinned draw has one of these per bone and the
    // modelview stack has no part in it at all.
    float mvp[FixedFunction::kPalette * 16];
    if (skinned) {
        for (int i = 0; i < FixedFunction::kPalette; ++i)
            matMul(ff_.stack[1][ff_.top[1]], ff_.palette[i], mvp + 16 * i);
        glUniformMatrix4fv(ff_.u_palette[variant], FixedFunction::kPalette, GL_FALSE, mvp);
    } else {
        // A projection made for the surface a view had before the renderer
        // gave it its old shape back (watchTheTurn), by a guest that built it
        // from the renderbuffer it was given at first and never again. On a
        // device that surface was the transpose, and so was the projection
        // made from it. A cocos2d director sets glOrthof 0 1024 0 768 once from
        // its view's first frame and turns its landscape scene a quarter into
        // it each frame by the frame it reads then, so the scene goes 1024
        // across into 768 -- its right-hand side cut -- and 768 up into 1024,
        // the bottom quarter of the window black. Drawn with the spans
        // exchanged; glGet still answers the guest's matrix. The viewport made
        // from the same surface is answered the same way in
        // applyViewportAndScissor.
        const float* proj = ff_.stack[1][ff_.top[1]];
        float exchanged[16];
        int tw = 0, th = 0;
        float sc = 1.0f;
        if (metalGlTurnedBackFrom(&tw, &th, &sc) &&
            (orthoSpanning(proj, (float)tw, (float)th) ||
             orthoSpanning(proj, tw / sc, th / sc))) {
            memcpy(exchanged, proj, sizeof exchanged);
            exchanged[0] *= (float)tw / (float)th;
            exchanged[5] *= (float)th / (float)tw;
            proj = exchanged;
            static bool said = false;
            if (!said) {
                said = true;
                NSLog(@"ios32: the guest's projection spans the %dx%d surface its view had "
                      @"before the turn back; drawn with the %dx%d one a device would "
                      @"have had it make", tw, th, th, tw);
            }
        }
        matMul(proj, ff_.stack[0][ff_.top[0]], mvp);
        glUniformMatrix4fv(ff_.u_mvp[variant], 1, GL_FALSE, mvp);
        metalGlNoteFixedFunctionMvp(mvp);
    }
    // The planes, looked up by name each draw: they are set on the handful of
    // draws that clip and on none of the rest, so the cost sits where the
    // feature is used rather than in a slot every variant carries.
    //
    // A plane the guest has not enabled goes up as all zeroes rather than as a
    // bit in a mask the shader tests. The distance to it is then exactly zero
    // for every fragment, which is inside, so the shader needs no mask at all
    // -- and cannot have one, because GLSL ES 1.00 has no bitwise operators.
    if (clip_on) {
        GLuint prog = ff_.program[variant];
        float planes[FixedFunction::kClipPlanes * 4] = {};
        for (int i = 0; i < FixedFunction::kClipPlanes; ++i)
            if (ff_.clip_on[i])
                memcpy(planes + 4 * i, ff_.clip_plane[i], 4 * sizeof(float));
        glUniform4fv(glGetUniformLocation(prog, "u_clip"),
                     FixedFunction::kClipPlanes, planes);
        // The modelview alone, because the planes are already in eye
        // coordinates and the distance is taken there.
        glUniformMatrix4fv(glGetUniformLocation(prog, "u_mv"), 1, GL_FALSE,
                           ff_.stack[0][ff_.top[0]]);
    }
    // Fog, looked up by name for the same reason the planes are: it is set on
    // the draws that fog and on none of the rest, so it costs nothing in the
    // variants that do not declare it.
    if (ff_.fog_on) {
        GLuint prog = ff_.program[variant];
        glUniform1i(glGetUniformLocation(prog, "u_fog_mode"), ff_.fog_mode);
        glUniform3f(glGetUniformLocation(prog, "u_fog_color"), ff_.fog_color[0],
                    ff_.fog_color[1], ff_.fog_color[2]);
        glUniform3f(glGetUniformLocation(prog, "u_fog_params"), ff_.fog_start,
                    ff_.fog_end, ff_.fog_density);
        // The modelview, which the clip branch above may already have sent --
        // sending it twice is a redundant write and not a wrong one, and the
        // alternative is a flag threaded between two independent features.
        if (!clip_on) {
            glUniformMatrix4fv(glGetUniformLocation(prog, "u_mv"), 1, GL_FALSE,
                               ff_.stack[0][ff_.top[0]]);
        }
    }
    // Lighting, on the same terms as the two above: looked up by name on the
    // draws that light and costing nothing on the rest.
    if (lit) {
        GLuint prog = ff_.program[variant];
        const float* mv = ff_.stack[0][ff_.top[0]];
        if (!clip_on && !ff_.fog_on)
            glUniformMatrix4fv(glGetUniformLocation(prog, "u_mv"), 1, GL_FALSE, mv);
        float nm[9];
        glkNormalMatrix(mv, nm);
        glUniformMatrix3fv(glGetUniformLocation(prog, "u_normal_matrix"), 1,
                           GL_FALSE, nm);
        glUniform4fv(glGetUniformLocation(prog, "u_mat_ambient"), 1, ff_.mat_ambient);
        glUniform4fv(glGetUniformLocation(prog, "u_mat_diffuse"), 1, ff_.mat_diffuse);
        glUniform4fv(glGetUniformLocation(prog, "u_mat_specular"), 1, ff_.mat_specular);
        glUniform4fv(glGetUniformLocation(prog, "u_mat_emission"), 1, ff_.mat_emission);
        glUniform1f(glGetUniformLocation(prog, "u_mat_shininess"), ff_.mat_shininess);
        glUniform4fv(glGetUniformLocation(prog, "u_scene_ambient"), 1,
                     ff_.scene_ambient);
        glUniform1f(glGetUniformLocation(prog, "u_normalise"),
                    renormalises() ? 1.0f : 0.0f);
        // The eight lights, packed into the arrays the shader loops over. The
        // spot cone is one vec4: the direction, the exponent and the cosine of
        // the cutoff. A cutoff of 180 degrees means no cone at all, and its
        // cosine is -1 -- which the shader tests for rather than computing,
        // because no dot product is below -1 and the cone would never cut.
        float amb[FixedFunction::kLights * 4], dif[FixedFunction::kLights * 4];
        float spc[FixedFunction::kLights * 4], pos[FixedFunction::kLights * 4];
        float att[FixedFunction::kLights * 3], spot[FixedFunction::kLights * 4];
        float exps[FixedFunction::kLights], on[FixedFunction::kLights];
        for (int i = 0; i < FixedFunction::kLights; ++i) {
            memcpy(amb + 4 * i, ff_.light_ambient[i], 4 * sizeof(float));
            memcpy(dif + 4 * i, ff_.light_diffuse[i], 4 * sizeof(float));
            memcpy(spc + 4 * i, ff_.light_specular[i], 4 * sizeof(float));
            memcpy(pos + 4 * i, ff_.light_position[i], 4 * sizeof(float));
            memcpy(att + 3 * i, ff_.light_atten[i], 3 * sizeof(float));
            memcpy(spot + 4 * i, ff_.light_spot_dir[i], 3 * sizeof(float));
            spot[4 * i + 3] = ff_.light_spot_cutoff[i] >= 180.0f
                                  ? -1.0f
                                  : cosf(ff_.light_spot_cutoff[i] * 3.14159265f / 180.0f);
            exps[i] = ff_.light_spot_exp[i];
            on[i] = ff_.light_on[i] ? 1.0f : 0.0f;
        }
        glUniform4fv(glGetUniformLocation(prog, "u_light_ambient"),
                     FixedFunction::kLights, amb);
        glUniform4fv(glGetUniformLocation(prog, "u_light_diffuse"),
                     FixedFunction::kLights, dif);
        glUniform4fv(glGetUniformLocation(prog, "u_light_specular"),
                     FixedFunction::kLights, spc);
        glUniform4fv(glGetUniformLocation(prog, "u_light_position"),
                     FixedFunction::kLights, pos);
        glUniform3fv(glGetUniformLocation(prog, "u_light_atten"),
                     FixedFunction::kLights, att);
        glUniform4fv(glGetUniformLocation(prog, "u_light_spot"),
                     FixedFunction::kLights, spot);
        glUniform1fv(glGetUniformLocation(prog, "u_light_spot_exp"),
                     FixedFunction::kLights, exps);
        glUniform1fv(glGetUniformLocation(prog, "u_light_on"),
                     FixedFunction::kLights, on);
        // The normal a vertex gets when there is no array to read one from,
        // through the generic attribute -- which is exactly what GL does with
        // a disabled array, and is why glNormal3f needs no variant of its own.
        // Through glVertexAttrib4f rather than the 3f spelling, which looks
        // like the natural one and is not routed: gl_dispatch.h sends 4f and
        // 4fv to metal_gl and nothing else, because no guest calls the others
        // -- so a 3f here reached the real driver and was lost entirely under
        // Metal. The differential harness said so in one line: GL 0808ffff and
        // Metal 080808ff for a shader whose whole output was the normal. The
        // fourth component is not read; a normal is a vec3 attribute.
        if (!ff_.array_on[5])
            glVertexAttrib4f(5, ff_.normal[0], ff_.normal[1], ff_.normal[2], 0.0f);
        // And the colour, when GL_COLOR_MATERIAL made it the material and the
        // guest is not sending one per vertex.
        if (ff_.color_material && !ff_.array_on[2]) {
            glVertexAttrib4f(2, ff_.color[0], ff_.color[1], ff_.color[2],
                             ff_.color[3]);
        }
    }
    // IOS32_FFWATCH: one line per distinct fixed-function draw -- its variant
    // (bit 1 textured, bit 2 per-vertex colour, the env mode above that), the
    // bound texture, the constant colour glColor last set, and the two env
    // scales -- deduplicated so a static screen prints its handful of draws once
    // and then goes quiet. Built to answer "which draw is black and why" without
    // guessing a trace window: a flat draw whose colour is 0,0,0 was told to be
    // black, an env scale of 0 paints it black, and a per-vertex draw (bit 2)
    // takes its colour from the array instead, which this cannot show but names.
    if (ffWatchOn()) {
        // Both units' bindings, and which unit is active -- because
        // GL_TEXTURE_BINDING_2D answers for the active one, so a single number
        // here is the texture of whichever unit the guest happened to leave
        // selected, and reading it as unit zero's is how a two-unit draw gets
        // diagnosed backwards.
        const int saved = ff_.active_unit;
        GLint bt[FixedFunction::kTexUnits] = {0};
        for (int u = 0; u < FixedFunction::kTexUnits; ++u) {
            glActiveTexture(GL_TEXTURE0 + u);
            glGetIntegerv(GL_TEXTURE_BINDING_2D, &bt[u]);
        }
        glActiveTexture(GL_TEXTURE0 + saved);
        char d[256];
        if (variant & 4) {
            // And the second unit's environment, which is what decides whether
            // its texture tints the first one's result or replaces it with
            // nothing. A two-unit draw that vanishes has said something here.
            const auto& u1 = ff_.unit[1];
            snprintf(d, sizeof d,
                     "D[v%d %s t%d+t%d a%d e%d/%d s%.0f,%.0f c%#x/%#x "
                     "sr%#x,%#x,%#x or%#x,%#x sa%#x,%#x oa%#x,%#x]",
                     variant, (variant & 2) ? "vcol" : "flat", bt[0], bt[1],
                     saved, ff_.unit[0].env, u1.env, u1.rgb_scale,
                     u1.alpha_scale, u1.combine_rgb, u1.combine_alpha,
                     u1.src_rgb[0], u1.src_rgb[1], u1.src_rgb[2],
                     u1.op_rgb[0], u1.op_rgb[1],
                     u1.src_alpha[0], u1.src_alpha[1],
                     u1.op_alpha[0], u1.op_alpha[1]);
            // And the two coordinate arrays as the guest pointed them. A
            // second unit whose array was never pointed reads a constant, and
            // sampling a mask at one fixed texel is indistinguishable in a
            // picture from a mask that is simply transparent. size 0 is "never
            // pointed"; a buffer-backed array records ptr 0 and keeps the rest.
            const auto& a0 = array_[1];
            const auto& a1a = array_[6];
            // And each unit's texture matrix, as its diagonal and translation.
            // There is one stack per unit now, and which one a guest's matrix
            // landed on is the difference between a coordinate scaled and a
            // coordinate not -- invisible in every other line here.
            constexpr int t0 = FixedFunction::kTexStack0;
            const float* m0 = ff_.stack[t0][ff_.top[t0]];
            const float* m1 = ff_.stack[t0 + 1][ff_.top[t0 + 1]];
            const size_t at = strlen(d);
            snprintf(d + at - 1, sizeof d - at + 1,
                     " tc%d/%#x/%d@%#x+%d/%#x/%d@%#x m[%.2f,%.2f,%.2f,%.2f]"
                     "+[%.2f,%.2f,%.2f,%.2f]]",
                     a0.size, a0.type, a0.stride, a0.ptr, a1a.size, a1a.type,
                     a1a.stride, a1a.ptr, m0[0], m0[5], m0[12], m0[13], m1[0],
                     m1[5], m1[12], m1[13]);
        } else {
            // The texture of the unit the draw reads: unit one's when it
            // reads that one alone.
            snprintf(d, sizeof d, "D[v%d %s t%d%s]", variant,
                     (variant & 2) ? "vcol" : "flat", bt[first],
                     unit1_alone ? " unit1" : "");
        }
        ffWatchAppend(d);
    }
    if (calls_ >= traceFirst() && calls_ < traceFirst() + traceCount()) {
        // Where the guest's geometry is going to land, which is the one thing
        // no amount of looking at the draw call itself will say. For a skinned
        // draw this is the first bone's, which is as much as one line holds.
        NSLog(@"ios32:    fixed-function variant %d scale %.1f/%.1f colour "
               "%.2f %.2f %.2f %.2f | mvp "
               "[%.3f %.3f %.3f %.3f | %.3f %.3f %.3f %.3f | %.3f %.3f %.3f %.3f | "
               "%.3f %.3f %.3f %.3f]", variant, ff_.unit[0].rgb_scale, ff_.unit[0].alpha_scale,
              ff_.color[0], ff_.color[1], ff_.color[2],
              ff_.color[3], mvp[0], mvp[1], mvp[2], mvp[3], mvp[4], mvp[5], mvp[6], mvp[7],
              mvp[8], mvp[9], mvp[10], mvp[11], mvp[12], mvp[13], mvp[14], mvp[15]);
        (void)0;
        // And what the light is, on a draw that has any. The line above says a
        // draw was lit and nothing says what with, which is the whole of "the
        // model is dark": the switch, the material and the light's own colour
        // each make it dark on their own and the picture cannot tell them
        // apart. Each light that is on has a line of its own after it: where
        // it is and where its cone points in eye coordinates, which is where
        // the vertices and the normals are when it is asked.
        if (lit) {
            int on_mask = 0;
            for (int i = 0; i < FixedFunction::kLights; ++i)
                if (ff_.light_on[i]) on_mask |= 1 << i;
            // What a unit normal comes out of the normal matrix as. GL does
            // not renormalise unless it is asked to, so a modelview that
            // scales makes every normal shorter or longer by the inverse of
            // that scale and the diffuse term follows it -- which is one of
            // the ways a lit model comes out dark with everything else set
            // correctly.
            float nm[9];
            glkNormalMatrix(ff_.stack[0][ff_.top[0]], nm);
            const float col = sqrtf(nm[0] * nm[0] + nm[1] * nm[1] + nm[2] * nm[2]);
            NSLog(@"ios32:    ...lit: lights on %#x, normal array %s, colour "
                   "material %s, normalise %s (a unit normal comes out %.3f "
                   "long), scene ambient %.2f, material ambient %.2f "
                   "diffuse %.2f, a model at eye [%.2f %.2f %.2f]",
                  on_mask, ff_.array_on[5] ? "yes" : "no",
                  ff_.color_material ? "on" : "off",
                  renormalises() ? "on" : "off", col, ff_.scene_ambient[0],
                  ff_.mat_ambient[0], ff_.mat_diffuse[0],
                  ff_.stack[0][ff_.top[0]][12], ff_.stack[0][ff_.top[0]][13],
                  ff_.stack[0][ff_.top[0]][14]);
            for (int i = 0; i < FixedFunction::kLights; ++i) {
                if (!ff_.light_on[i]) continue;
                NSLog(@"ios32:    ...light%d: ambient %.2f diffuse %.2f at eye "
                       "[%.2f %.2f %.2f %.2f], cone of %.0f degrees along "
                       "[%.2f %.2f %.2f], fades by %.2f %.2f %.2f",
                      i, ff_.light_ambient[i][0], ff_.light_diffuse[i][0],
                      ff_.light_position[i][0], ff_.light_position[i][1],
                      ff_.light_position[i][2], ff_.light_position[i][3],
                      ff_.light_spot_cutoff[i], ff_.light_spot_dir[i][0],
                      ff_.light_spot_dir[i][1], ff_.light_spot_dir[i][2],
                      ff_.light_atten[i][0], ff_.light_atten[i][1],
                      ff_.light_atten[i][2]);
            }
        }
    }
    // A location of -1 is what a variant that does not declare the uniform
    // reports, and GL discards the write rather than raising anything.
    glUniform3f(ff_.u_rgb[variant], ff_.color[0], ff_.color[1], ff_.color[2]);
    glUniform1f(ff_.u_alpha[variant], ff_.color[3]);
    glUniform1i(ff_.u_texture[variant], first);
    // The vector spelling, and not because two floats want an array: only
    // glUniform2fv is routed to the Metal backend, so the 2f form would reach
    // the real driver and be lost -- which is the trap glVertexAttrib3f fell
    // into above.
    glUniform1i(ff_.u_alpha_func[variant], ff_.alpha_func);
    glUniform1f(ff_.u_alpha_ref[variant], ff_.alpha_ref);
    // The vector spelling for the reason the two above give.
    {
        const GLfloat size = std::min(std::max(ff_.point_size, ff_.point_min), ff_.point_max);
        glUniform1fv(ff_.u_point_size[variant], 1, &size);
        // And the same range for a size that arrives per point.
        if (ff_.u_point_range[variant] >= 0) {
            const GLfloat range[2] = {ff_.point_min, ff_.point_max};
            glUniform2fv(ff_.u_point_range[variant], 1, range);
        }
    }
    // The combiner's parameters, looked up by name on the draws that use one
    // and costing nothing on the rest -- the same terms the clip planes, the
    // fog and the lights are set on. There are thirteen of them and they change
    // between draws, which is exactly why they are uniforms and not a variant.
    // The environment, both units of it, on every textured draw. Eleven
    // integers and two vectors a unit, rather than a shader per combination:
    // that is the trade that let the second unit in without the variant table
    // growing, and it is what lets a guest change the mode between draws.
    if (drawn_textured) {
        constexpr int kU = FixedFunction::kTexUnits;
        GLuint prog = ff_.program[variant];
        GLint mode[kU], crgb[kU], calpha[kU];
        GLint srgb[3 * kU], salpha[3 * kU], orgb[3 * kU], oalpha[3 * kU];
        GLfloat scale[2 * kU], colour[4 * kU];
        // The shader's first unit is the guest's unit `first`: unit zero, or
        // unit one when the draw reads that one alone.
        for (int u = 0; u < kU; ++u) {
            const FixedFunction::TexUnit& tu = ff_.unit[u == 0 ? first : u];
            mode[u] = tu.env;
            crgb[u] = tu.combine_rgb;
            calpha[u] = tu.combine_alpha;
            for (int i = 0; i < 3; ++i) {
                srgb[u * 3 + i] = tu.src_rgb[i];
                salpha[u * 3 + i] = tu.src_alpha[i];
                orgb[u * 3 + i] = tu.op_rgb[i];
                oalpha[u * 3 + i] = tu.op_alpha[i];
            }
            scale[u * 2] = tu.rgb_scale;
            scale[u * 2 + 1] = tu.alpha_scale;
            for (int i = 0; i < 4; ++i) colour[u * 4 + i] = tu.env_color[i];
        }
        glUniform1iv(glGetUniformLocation(prog, "u_env_mode"), kU, mode);
        glUniform1iv(glGetUniformLocation(prog, "u_comb_rgb"), kU, crgb);
        glUniform1iv(glGetUniformLocation(prog, "u_comb_a"), kU, calpha);
        glUniform1iv(glGetUniformLocation(prog, "u_src_rgb"), 3 * kU, srgb);
        glUniform1iv(glGetUniformLocation(prog, "u_src_a"), 3 * kU, salpha);
        glUniform1iv(glGetUniformLocation(prog, "u_op_rgb"), 3 * kU, orgb);
        glUniform1iv(glGetUniformLocation(prog, "u_op_a"), 3 * kU, oalpha);
        glUniform2fv(glGetUniformLocation(prog, "u_env_scale"), kU, scale);
        // What each unit's texture is made of, which REPLACE, DECAL and ADD
        // read; see ffFragmentSource. Asked of the record both backends keep.
        GLint base[kU];
        for (int u = 0; u < kU; ++u)
            base[u] = ffTextureBaseClass(metalGlUnitTextureBaseFormat(u == 0 ? first : u));
        glUniform1iv(glGetUniformLocation(prog, "u_tex_base"), kU, base);
        GLfloat bias[kU];
        for (int u = 0; u < kU; ++u) bias[u] = ff_.unit[u == 0 ? first : u].lod_bias;
        glUniform1fv(glGetUniformLocation(prog, "u_lod_bias"), kU, bias);
        glUniform4fv(glGetUniformLocation(prog, "u_env_colour"), kU, colour);
        // Which image unit each sampler reads. The guest's own glActiveTexture
        // put the textures there; this only says which is which.
        glUniform1i(glGetUniformLocation(prog, "u_texture"), first);
        if (two_units) glUniform1i(glGetUniformLocation(prog, "u_texture1"), 1);
    }
    // The texture stack's top. It is sent on every textured draw rather than
    // folded into a variant bit, because a guest may change it between any two
    // draws -- so the alternative is testing it for identity every draw anyway,
    // and the shader it would save pays four multiply-adds per vertex. The
    // untextured variants do not declare the uniform, report -1, and GL drops
    // the write.
    if (ff_.u_texmtx[variant] >= 0) {
        constexpr int t0 = FixedFunction::kTexStack0;
        glUniformMatrix4fv(ff_.u_texmtx[variant], 1, GL_FALSE,
                           ff_.stack[t0 + first][ff_.top[t0 + first]]);
        // And the second unit's, which is a different stack -- see the comment
        // on FixedFunction::stack. Looked up by name rather than cached per
        // variant because only the two-unit variants declare it.
        if (two_units) {
            const GLint loc =
                glGetUniformLocation(ff_.program[variant], "u_texmtx1");
            if (loc >= 0)
                glUniformMatrix4fv(loc, 1, GL_FALSE,
                                   ff_.stack[t0 + 1][ff_.top[t0 + 1]]);
        }
    }
    return true;
}

GlesBridge::DrawTex& GlesBridge::drawTexBound() {
    GLint bound = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
    return draw_tex_[static_cast<unsigned>(bound)];
}

// GL_OES_draw_texture: a screen-aligned textured quad in window coordinates,
// with no matrix in the way. It is how a sprite engine of this era blits --
// some call nothing else -- and ES 2.0 dropped it along with the rest of the
// fixed pipeline, so it is drawn here through the same shim every other ES 1.1
// draw goes through.
//
// The extension's own arithmetic, from the specification: the quad covers
// (x, y) to (x + w, y + h) in window coordinates, its depth is the given z
// clamped to [0, 1] and mapped through the depth range, and its texture
// coordinates come from the bound texture's crop rectangle divided by the
// texture's size. The crop rectangle may be negative in either axis, which is
// how a guest flips a sprite, so the two edges are formed by adding rather
// than by taking a minimum.
bool GlesBridge::drawTexOES(float x, float y, float z, float w, float h) {
    ffBegin();
    GLint vp[4] = {0, 0, 0, 0};
    glGetIntegerv(GL_VIEWPORT, vp);
    if (vp[2] <= 0 || vp[3] <= 0) return true;
    GLfloat range[2] = {0.0f, 1.0f};
    glGetFloatv(GL_DEPTH_RANGE, range);
    const float zc = z < 0.0f ? 0.0f : (z > 1.0f ? 1.0f : z);
    const float zw = range[0] + zc * (range[1] - range[0]);
    // Window to normalised device coordinates, which is all the identity
    // matrix pair below leaves for the vertex shader to do.
    auto ndx = [&](float wx) { return (wx - vp[0]) * 2.0f / vp[2] - 1.0f; };
    auto ndy = [&](float wy) { return (wy - vp[1]) * 2.0f / vp[3] - 1.0f; };
    const float nz = zw * 2.0f - 1.0f;

    const DrawTex& d = drawTexBound();
    // Where the quad went, for the first few and then one in a hundred.
    //
    // Outside the trace budget for the reason the network and audio lines are:
    // a blit engine draws for as long as the app is up, and the budget is
    // spent on the first second. A quad the guest places outside the viewport
    // is drawn, clipped and invisible, and from a screenshot that is
    // indistinguishable from a quad that was never drawn or a texture that
    // never arrived -- so the numbers have to be said, as in 256x100 at
    // 600,-220 with the viewport 320x480.
    if (++draw_tex_count_ <= 6 || draw_tex_count_ % 100 == 0) {
        GLint bound = 0;
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
        NSLog(@"ios32: draw-texture #%llu %gx%g at %g,%g z %g | tex %d %dx%d "
              @"crop %d,%d %dx%d | viewport %d,%d %dx%d",
              draw_tex_count_, w, h, x, y, z, bound, d.w, d.h, d.crop[0],
              d.crop[1], d.crop[2], d.crop[3], vp[0], vp[1], vp[2], vp[3]);
    }
    const float tw = d.w > 0 ? static_cast<float>(d.w) : 1.0f;
    const float th = d.h > 0 ? static_cast<float>(d.h) : 1.0f;
    const float s0 = d.crop[0] / tw;
    const float t0 = d.crop[1] / th;
    const float s1 = (d.crop[0] + d.crop[2]) / tw;
    const float t1 = (d.crop[1] + d.crop[3]) / th;

    const float pos[12] = {
        ndx(x),     ndy(y),     nz,
        ndx(x + w), ndy(y),     nz,
        ndx(x),     ndy(y + h), nz,
        ndx(x + w), ndy(y + h), nz,
    };
    const float tc[8] = {s0, t0, s1, t0, s0, t1, s1, t1};

    // Everything this draw is about to stand on, so the guest's own arrays,
    // program and matrices are where it left them afterwards. A guest sets its
    // arrays once and draws many times; overwriting them here without putting
    // them back would take the next draw's geometry with it.
    const GLint prog = programInUse(), vbo = boundArrayBuffer();
    struct SavedAttrib {
        GLint enabled = 0, size = 0, type = 0, norm = 0, stride = 0, buffer = 0;
        void* ptr = nullptr;
    } saved[2];
    for (int i = 0; i < 2; ++i) {
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &saved[i].enabled);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_SIZE, &saved[i].size);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_TYPE, &saved[i].type);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_NORMALIZED, &saved[i].norm);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &saved[i].stride);
        glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING,
                            &saved[i].buffer);
        glGetVertexAttribPointerv(i, GL_VERTEX_ATTRIB_ARRAY_POINTER, &saved[i].ptr);
    }
    float saved_mv[16], saved_pr[16], saved_tx[16];
    memcpy(saved_mv, ff_.stack[0][ff_.top[0]], sizeof saved_mv);
    memcpy(saved_pr, ff_.stack[1][ff_.top[1]], sizeof saved_pr);
    constexpr int kTx0 = FixedFunction::kTexStack0;
    memcpy(saved_tx, ff_.stack[kTx0][ff_.top[kTx0]], sizeof saved_tx);
    const bool was_pos = ff_.array_on[0], was_tex = ff_.array_on[1];
    const bool was_colour = ff_.array_on[2], was_2d = ff_.unit[0].enabled;
    const bool was_tc1 = ff_.array_on[6];
    const bool was_palette = ff_.palette_on;

    matIdentity(ff_.stack[0][ff_.top[0]]);
    matIdentity(ff_.stack[1][ff_.top[1]]);
    // The specification generates the coordinates already in texture space, so
    // the texture matrix does not apply to them.
    matIdentity(ff_.stack[kTx0][ff_.top[kTx0]]);
    ff_.array_on[0] = ff_.array_on[1] = true;
    // The quad has one colour -- the current one -- and no colour array, and a
    // skinned variant would read matrix indices this draw does not supply.
    ff_.array_on[2] = false;
    ff_.array_on[6] = false;
    ff_.unit[0].enabled = true;
    ff_.palette_on = false;
    // A strip, so no point sprite and no per-point size reaches it.
    const bool was_points = ff_.drawing_points;
    ff_.drawing_points = false;

    bool drew = false;
    if (ffBind()) {
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        glEnableVertexAttribArray(0);
        glEnableVertexAttribArray(1);
        glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, pos);
        glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 0, tc);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        drew = true;
    } else {
        once("a draw-texture quad wanted a shader variant that would not "
             "build; the quad was dropped");
    }

    memcpy(ff_.stack[0][ff_.top[0]], saved_mv, sizeof saved_mv);
    memcpy(ff_.stack[1][ff_.top[1]], saved_pr, sizeof saved_pr);
    memcpy(ff_.stack[kTx0][ff_.top[kTx0]], saved_tx, sizeof saved_tx);
    ff_.array_on[0] = was_pos;
    ff_.array_on[1] = was_tex;
    ff_.array_on[2] = was_colour;
    ff_.array_on[6] = was_tc1;
    ff_.unit[0].enabled = was_2d;
    ff_.palette_on = was_palette;
    ff_.drawing_points = was_points;
    if (drew) {
        for (int i = 0; i < 2; ++i) {
            glBindBuffer(GL_ARRAY_BUFFER, saved[i].buffer);
            glVertexAttribPointer(i, saved[i].size ? saved[i].size : 4,
                                  saved[i].type ? saved[i].type : GL_FLOAT,
                                  saved[i].norm ? GL_TRUE : GL_FALSE,
                                  saved[i].stride, saved[i].ptr);
            if (saved[i].enabled) glEnableVertexAttribArray(i);
            else glDisableVertexAttribArray(i);
        }
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        glUseProgram(static_cast<GLuint>(prog));
    }
    return true;
}

// What the fixed-function arrays hold at the moment of a draw, decoded by the
// types the guest declared. A quad that comes out the wrong shape is either
// geometry the guest built that way or geometry this side read wrongly, and
// nothing short of the numbers separates the two.
void GlesBridge::traceArrays(GuestMemory& memory, int count) {
    static const char* kName[6] = {"pos", "tex", "col", "idx", "wgt", "nrm"};
    for (int slot = 0; slot < 6; ++slot) {
        const ClientArray& a = array_[slot];
        if (!a.ptr || !ff_.array_on[slot]) continue;
        const uint8_t* base = static_cast<const uint8_t*>(memory.host(a.ptr));
        if (!base) continue;
        int comp = a.type == GL_FLOAT || a.type == GL_FIXED ? 4
                   : a.type == GL_SHORT || a.type == GL_UNSIGNED_SHORT ? 2
                                                                       : 1;
        // GL's own rule for a stride of zero: the records are packed.
        int stride = a.stride ? a.stride : comp * a.size;
        // Only what the window has: see the pointer's own trace.
        const int records = count < 4 ? count : 4;
        if (records > 0 && !memory.readable(a.ptr, size_t(records - 1) * size_t(stride > 0 ? stride : 0) +
                                     size_t(a.size > 0 ? a.size : 0) * size_t(comp))) {
            NSLog(@"ios32:      %s size %d type %#x stride %d: (unreadable at %#x)", kName[slot],
                  a.size, a.type, stride, a.ptr);
            continue;
        }
        char line[320];
        int at = 0;
        for (int v = 0; v < count && v < 4 && at < 280; ++v) {
            const uint8_t* rec = base + static_cast<size_t>(v) * stride;
            at += snprintf(line + at, sizeof line - at, " (");
            for (int c = 0; c < a.size && at < 280; ++c) {
                double val = 0;
                if (a.type == GL_FLOAT) {
                    float f;
                    memcpy(&f, rec + c * 4, 4);
                    val = f;
                } else if (a.type == GL_FIXED) {
                    int32_t x;
                    memcpy(&x, rec + c * 4, 4);
                    val = x / 65536.0;
                } else if (a.type == GL_SHORT) {
                    int16_t h;
                    memcpy(&h, rec + c * 2, 2);
                    val = h;
                } else if (a.type == GL_UNSIGNED_SHORT) {
                    uint16_t h;
                    memcpy(&h, rec + c * 2, 2);
                    val = h;
                } else if (a.type == GL_BYTE) {
                    val = static_cast<int8_t>(rec[c]);
                } else {
                    val = rec[c];
                }
                at += snprintf(line + at, sizeof line - at, "%s%g", c ? "," : "", val);
            }
            at += snprintf(line + at, sizeof line - at, ")");
        }
        NSLog(@"ios32:      %s size %d type %#x stride %d:%s", kName[slot], a.size, a.type,
              stride, line);
    }
}

void GlesBridge::readTextureBack(unsigned name) {
    // Everything upstream says the upload should have worked; this says whether
    // it did. Done at draw time rather than at upload time because a texture
    // whose filters have not been set yet is incomplete, and an incomplete
    // texture cannot be attached to a framebuffer at all -- which is what made
    // the first attempt at this report GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT
    // and say nothing about the pixels.
    GLuint fbo = 0;
    GLint prev = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prev);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                           name, 0);
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (st == GL_FRAMEBUFFER_COMPLETE) {
        uint8_t px[8] = {0};
        glReadPixels(0, 0, 2, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
        NSLog(@"ios32: texture %u readback at 0,0: %02x%02x%02x%02x %02x%02x%02x%02x",
              name, px[0], px[1], px[2], px[3], px[4], px[5], px[6], px[7]);
        glReadPixels(340, 340, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
        NSLog(@"ios32: texture %u readback at 340,340: %02x%02x%02x%02x", name, px[0],
              px[1], px[2], px[3]);
    } else {
        NSLog(@"ios32: texture %u is not readable (fbo status %#x)", name, st);
    }
    glBindFramebuffer(GL_FRAMEBUFFER, static_cast<GLuint>(prev));
    glDeleteFramebuffers(1, &fbo);
    while (glGetError()) {}
}

// The bytes one texel of this format and type occupies in the guest's buffer.
// Only the ES 2.0 set, which is every combination a guest of this era can name.
// Zero for anything else, which the callers read as "do not touch the buffer" --
// counting the non-zero bytes of a 4x4 GL_RGB upload as though it were RGBA read
// sixteen bytes past the end of a forty-eight byte buffer.
uint32_t texelBytes(GLenum format, GLenum type) {
    if (type == GL_UNSIGNED_SHORT_4_4_4_4 || type == GL_UNSIGNED_SHORT_5_5_5_1 ||
        type == GL_UNSIGNED_SHORT_5_6_5)
        return 2;
    if (type != GL_UNSIGNED_BYTE) return 0;
    switch (format) {
        case GL_RGBA: return 4;
        // The camera's own layout, and the one every capture frame on this
        // platform arrives in. Missing here, so every upload of a camera frame
        // reported "0 of the first 0 bytes non-zero" and printed no pixels at
        // all -- which reads exactly like an upload that carried nothing, and
        // is the reason a black picture on the phone could not be told from a
        // camera frame that never got there.
        case GL_BGRA_EXT: return 4;
        case GL_RGB: return 3;
        case GL_LUMINANCE_ALPHA: return 2;
        case GL_LUMINANCE:
        case GL_ALPHA: return 1;
        default: return 0;
    }
}

// IOS32_TEXDUMP=N writes every level-zero upload at least N pixels wide to
// Documents/tex<name>.ppm, decoded from whatever `type` the guest used. The
// count of non-zero bytes beside every upload says a texture is not empty; it
// does not say it is the right picture, and "the character is black" is a
// question about the picture. Zero-length or unreadable pixels are skipped.
void dumpTexture(GLint name, GLint level, GLsizei w, GLsizei h, GLenum format,
                 GLenum type, const uint8_t* src) {
    static const int want = [] {
        const char* v = getenv("IOS32_TEXDUMP");
        return v ? atoi(v) : 0;
    }();
    if (want <= 0 || level != 0 || !src || w < want || h < want) return;
    const uint32_t bytes = texelBytes(format, type);
    if (!bytes) return;
    NSString* path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES)[0]
                         stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"tex%d.ppm", name]];
    FILE* f = fopen(path.UTF8String, "wb");
    if (!f) return;
    fprintf(f, "P6\n%d %d\n255\n", w, h);
    for (size_t i = 0; i < size_t(w) * h; ++i) {
        const uint8_t* p = src + i * bytes;
        uint8_t rgb[3] = {0, 0, 0};
        if (type == GL_UNSIGNED_BYTE) {
            // bytes is the component count for this type: 4, 3, 2 or 1.
            if (bytes >= 3) { rgb[0] = p[0]; rgb[1] = p[1]; rgb[2] = p[2]; }
            else rgb[0] = rgb[1] = rgb[2] = p[0];  // luminance or alpha
        } else {
            uint16_t v = uint16_t(p[0] | (p[1] << 8));
            if (type == GL_UNSIGNED_SHORT_5_6_5) {
                rgb[0] = uint8_t((v >> 11 & 31) * 255 / 31);
                rgb[1] = uint8_t((v >> 5 & 63) * 255 / 63);
                rgb[2] = uint8_t((v & 31) * 255 / 31);
            } else if (type == GL_UNSIGNED_SHORT_5_5_5_1) {
                rgb[0] = uint8_t((v >> 11 & 31) * 255 / 31);
                rgb[1] = uint8_t((v >> 6 & 31) * 255 / 31);
                rgb[2] = uint8_t((v >> 1 & 31) * 255 / 31);
            } else {
                rgb[0] = uint8_t((v >> 12 & 15) * 17);
                rgb[1] = uint8_t((v >> 8 & 15) * 17);
                rgb[2] = uint8_t((v >> 4 & 15) * 17);
            }
        }
        fwrite(rgb, 1, 3, f);
    }
    fclose(f);
    NSLog(@"ios32:    texture %d (%dx%d fmt %#x type %#x) written to tex%d.ppm",
          name, w, h, format, type, name);
}

// The subimage twin of dumpTexture, and the same reason glCompressedTexImage2D
// grew a line of its own: a texture allocated empty and then filled with
// glTexSubImage2D never reaches dumpTexture -- its level-zero glTexImage2D
// carried no pixels -- so the only place the picture exists is the pieces that
// arrive here. An icon sheet built that way is one the plain dumps cannot show
// at all. Each piece is written under the texture name and its offset, so a
// sheet assembled from strips reads back strip by strip.
void dumpSubTexture(GLint name, GLint xoff, GLint yoff, GLsizei w, GLsizei h,
                    GLenum format, GLenum type, const uint8_t* src) {
    static const int want = [] {
        const char* v = getenv("IOS32_TEXDUMP");
        return v ? atoi(v) : 0;
    }();
    if (want <= 0 || !src || w < want || h < want) return;
    const uint32_t bytes = texelBytes(format, type);
    if (!bytes) return;
    NSString* path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES)[0]
                         stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"tex%d.sub_%d_%d.ppm",
                                                        name, xoff, yoff]];
    FILE* f = fopen(path.UTF8String, "wb");
    if (!f) return;
    fprintf(f, "P6\n%d %d\n255\n", w, h);
    for (size_t i = 0; i < size_t(w) * h; ++i) {
        const uint8_t* p = src + i * bytes;
        uint8_t rgb[3] = {0, 0, 0};
        if (type == GL_UNSIGNED_BYTE) {
            if (bytes >= 3) { rgb[0] = p[0]; rgb[1] = p[1]; rgb[2] = p[2]; }
            else rgb[0] = rgb[1] = rgb[2] = p[0];
        } else {
            uint16_t v = uint16_t(p[0] | (p[1] << 8));
            if (type == GL_UNSIGNED_SHORT_5_6_5) {
                rgb[0] = uint8_t((v >> 11 & 31) * 255 / 31);
                rgb[1] = uint8_t((v >> 5 & 63) * 255 / 63);
                rgb[2] = uint8_t((v & 31) * 255 / 31);
            } else if (type == GL_UNSIGNED_SHORT_5_5_5_1) {
                rgb[0] = uint8_t((v >> 11 & 31) * 255 / 31);
                rgb[1] = uint8_t((v >> 6 & 31) * 255 / 31);
                rgb[2] = uint8_t((v >> 1 & 31) * 255 / 31);
            } else {
                rgb[0] = uint8_t((v >> 12 & 15) * 17);
                rgb[1] = uint8_t((v >> 8 & 15) * 17);
                rgb[2] = uint8_t((v >> 4 & 15) * 17);
            }
        }
        fwrite(rgb, 1, 3, f);
    }
    fclose(f);
    NSLog(@"ios32:    subtexture %d (%dx%d at %d,%d fmt %#x type %#x) -> "
          @"tex%d.sub_%d_%d.ppm",
          name, w, h, xoff, yoff, format, type, name, xoff, yoff);
}

// See the call in glCompressedTexImage2D. Named for the size the plain dump
// uses, so that one variable asks for both.
void dumpCompressedTexture(GLint name, GLint level, GLsizei w, GLsizei h,
                           GLenum format, GLsizei size, const uint8_t* src) {
    static const int want = [] {
        const char* v = getenv("IOS32_TEXDUMP");
        return v ? atoi(v) : 0;
    }();
    if (want <= 0 || level != 0 || !src || size <= 0 || w < want || h < want) return;
    NSString* path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES)[0]
                         stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"tex%d.%dx%d.%04x.bin",
                                                        name, w, h, format]];
    FILE* f = fopen(path.UTF8String, "wb");
    if (!f) return;
    fwrite(src, 1, size_t(size), f);
    fclose(f);
    NSLog(@"ios32:    texture %d (%dx%d format %#06x, %d bytes) written to %@",
          name, w, h, format, size, path.lastPathComponent);
}

void GlesBridge::dumpFrame() {
    GLint vp[4] = {0, 0, 0, 0}, fb = 0;
    glGetIntegerv(GL_VIEWPORT, vp);
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fb);
    int w = vp[2], h = vp[3];
    if (w <= 0 || h <= 0) return;
    std::vector<uint8_t> px(size_t(w) * h * 4);
    glReadPixels(vp[0], vp[1], w, h, GL_RGBA, GL_UNSIGNED_BYTE, px.data());
    NSString* path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES)[0]
                         stringByAppendingPathComponent:@"fb.ppm"];
    if (FILE* f = fopen(path.UTF8String, "wb")) {
        fprintf(f, "P6\n%d %d\n255\n", w, h);
        // OpenGL's origin is bottom-left; PPM's is top-left.
        for (int y = h - 1; y >= 0; --y) {
            for (int x = 0; x < w; ++x) fwrite(&px[(size_t(y) * w + x) * 4], 1, 3, f);
        }
        fclose(f);
        NSLog(@"ios32: wrote framebuffer %dx%d (fb %d) to fb.ppm", w, h, fb);
    }
}

bool GlesBridge::call(const std::string& sym_name, Interpreter& interpreter,
                      GuestMemory& memory, GuestHeap& heap, std::string* err, uint16_t entry) {
    return call(sym_name, interpreter.cpu(), memory, heap, err, entry);
}

bool GlesBridge::call(const std::string& sym_name, CpuState& cpu, GuestMemory& memory,
                      GuestHeap& heap, std::string* err, uint16_t entry) {
    // One guest thread at a time in the renderer. See ios32::GlLock: the
    // backend's command buffer and the encoder open on it are one per process,
    // a GL call arrives holding the bridge's section and a present arrives
    // without it, and those two do not exclude each other. When a guest's
    // camera thread and its main thread both ask the same buffer for an
    // encoder, Metal ends the process with `A command encoder is already
    // encoding to this command buffer'.
    //
    // At the door rather than inside each entry point: this function is the one
    // way a guest reaches either backend, so a rule stated here is a rule about
    // all of them, and there is nowhere for a new entry point to be added that
    // would quietly not be covered.
    GlLock gl_lock;
    const Sym sym(sym_name);  // see bridge_sym.h
    // Which arm this name enters at; see the switch, and entrySection.
    if (entry == kEntryLookUp) entry = entrySection(sym_name);
    Args a(cpu, memory);
    auto ret = [&](uint32_t v) { cpu.r[0] = v; };
    // A guest pointer of zero has to stay null, not become the window base.
    auto ptr = [&](uint32_t g) -> void* { return g ? memory.host(g) : nullptr; };
    // The pixels of an ES 3.0 upload: a byte offset with a pixel unpack buffer
    // bound, a guest pointer without one -- glVertexAttribPointer's two
    // readings of one argument, asked of GL for the reason boundArrayBuffer
    // gives. Only an ES 3.0 context has the binding; asking an ES 2.0 one
    // would leave GL_INVALID_ENUM where the guest reads its own errors.
    auto unpack = [&](uint32_t p) -> const void* {
        GLint pbo = 0;
        if (!metalGlActive() && es3Context())
            glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &pbo);
        return pbo ? reinterpret_cast<const void*>(static_cast<uintptr_t>(p)) : ptr(p);
    };
    // An array of guest pointers to strings, as the array of host pointers the
    // driver reads both levels of.
    auto hostStrings = [&](uint32_t names, GLsizei count) {
        std::vector<const GLchar*> host;
        for (GLsizei i = 0; i < count && names; ++i) {
            const uint32_t g = memory.read<uint32_t>(names + 4u * static_cast<uint32_t>(i));
            host.push_back(g ? reinterpret_cast<const GLchar*>(memory.host(g)) : "");
        }
        return host;
    };
    // A string GL answered, in guest memory, because the guest keeps the
    // pointer. Treated as untrusted: a bad enum, or a context that is not
    // current, can hand back something that is not a string, and hashing it as
    // one walks off the end of the world.
    auto toGuest = [&](const char* str) -> uint32_t {
        if (!str || strnlen(str, 4096) >= 4096) return 0;
        auto it = strings_.find(str);
        if (it == strings_.end()) {
            size_t n = strlen(str) + 1;
            uint32_t g = heap.alloc(static_cast<uint32_t>(n));
            if (g) memcpy(memory.host(g), str, n);
            it = strings_.emplace(str, g).first;
        }
        return it->second;
    };
    // An error of a call this side answers without asking GL, kept for the
    // guest's glGetError behind any GL already had.
    auto raise = [&](GLenum error) {
        if (held_gl_error_) return;
        const GLenum before = glGetError();
        held_gl_error_ = before ? before : error;
    };
    // A call that waits for the GPU, made with neither the renderer nor the
    // bridge held: a wait is as long as the guest asks for, every other guest
    // thread's drawing would stand still for it, and one of them may be what it
    // waits for. The two go back in the order a GL call takes them in. There is
    // a bridge wherever a guest is running; tools/metal_gl_check.mm calls this
    // one with none.
    auto waitOutside = [](auto&& wait) {
        const OutsideTheRenderer unheld;
        std::optional<OutsideTheBridge> out;
        if (ObjCBridge* bridge = ObjCBridge::live()) out.emplace(*bridge, true);
        wait();
    };

#include "gles_bridge/call_state_buffers_textures.mm"
#include "gles_bridge/call_framebuffers_programs.mm"
#include "gles_bridge/call_fixed_function.mm"
#include "gles_bridge/call_queries_es3.mm"
#include "gles_bridge/call_samplers_pipelines.mm"
    }  // switch (entry)

    --calls_;
    (void)err;
    return false;
}

}  // namespace ios32

#endif  // TARGET_OS_IPHONE
