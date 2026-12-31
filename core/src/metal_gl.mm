// OpenGL ES 2.0 on Metal. See ios32/metal_gl.h for why.
//
// The shape of the problem is that GL is a state machine and Metal is not. GL
// lets blending, the shader and the vertex layout be set in any order at any
// time and works out the combination when a draw arrives; Metal wants that
// combination baked into a pipeline state object well before then. So every
// piece of GL state is recorded here as it is set, and the draw is where it is
// collapsed into a pipeline -- cached, because compiling one takes milliseconds
// and a frame issues dozens of draws.
//
// Three conversions are not obvious and are easy to get subtly wrong:
//
//   * Clip space. GL's z runs from -w to w, Metal's from 0 to w. The fixup is
//     appended to every translated vertex shader; without it the depth test
//     compares against the wrong half of the buffer and geometry vanishes in
//     patches rather than all at once.
//   * Window origin. GL measures viewport and scissor rectangles from the
//     bottom of the framebuffer, Metal from the top. A scissor set the GL way
//     and read the Metal way clips the wrong band of the screen, and looks like
//     a geometry bug.
//   * Vertex formats. Metal insists the type an attribute is declared with
//     matches the class of the format feeding it -- an integer format cannot
//     feed a float attribute. GL is happy to feed a vec4 from four unsigned
//     bytes and let the shader divide by 255, which guests do. Rather than
//     generate a shader variant per vertex layout, every attribute is widened
//     to float on the way in, which costs a copy that client-side arrays were
//     going to pay for anyway.
#include "ios32/metal_gl.h"

#include <TargetConditionals.h>
#include <mutex>

namespace ios32 {
// See GlLock. Outside the platform split because the door it is taken at --
// GlesBridge::call -- is one door for both backends, and because a lock that
// exists on one platform and not the other is a rule the tests cannot state.
namespace {
std::recursive_mutex g_gl_mutex;
// How many of g_gl_mutex's locks this thread has, which a recursive mutex does
// not say and a thread that means to let go of all of them has to know.
thread_local int t_gl_held = 0;
}  // namespace
GlLock::GlLock() { g_gl_mutex.lock(); ++t_gl_held; }
GlLock::~GlLock() { --t_gl_held; g_gl_mutex.unlock(); }
OutsideTheRenderer::OutsideTheRenderer() : held_(t_gl_held) {
    for (; t_gl_held; --t_gl_held) g_gl_mutex.unlock();
}
OutsideTheRenderer::~OutsideTheRenderer() {
    for (; t_gl_held < held_; ++t_gl_held) g_gl_mutex.lock();
}
}  // namespace ios32

// Both platforms: see metal_gl.h.
namespace ios32 {

bool expandPalettedTexture(uint32_t internalformat, int32_t level, int32_t width,
                           int32_t height, const uint8_t* data, size_t size,
                           std::vector<std::vector<uint8_t>>* levels) {
    if (internalformat < 0x8B90 || internalformat > 0x8B99 || level > 0 || width <= 0 ||
        height <= 0 || !data || !levels)
        return false;
    const unsigned kind = internalformat - 0x8B90;
    const bool four = kind < 5;
    const unsigned entries = four ? 16 : 256;
    // RGB8, RGBA8, R5_G6_B5, RGBA4, RGB5_A1, in that order for each width.
    const unsigned entry = (kind % 5) == 0 ? 3 : (kind % 5) == 1 ? 4 : 2;
    if (size < size_t(entries) * entry) return false;
    uint8_t palette[256][4];
    for (unsigned i = 0; i < entries; ++i) {
        const uint8_t* e = data + size_t(i) * entry;
        // The sixteen-bit entries are client shorts, which on the phone were
        // little-endian.
        const unsigned v = e[0] | (entry == 2 ? unsigned(e[1]) << 8 : 0u);
        uint8_t* out = palette[i];
        switch (kind % 5) {
            case 0: out[0] = e[0]; out[1] = e[1]; out[2] = e[2]; out[3] = 255; break;
            case 1: memcpy(out, e, 4); break;
            case 2:
                out[0] = uint8_t(((v >> 11) & 31) * 255 / 31);
                out[1] = uint8_t(((v >> 5) & 63) * 255 / 63);
                out[2] = uint8_t((v & 31) * 255 / 31);
                out[3] = 255;
                break;
            case 3:
                out[0] = uint8_t(((v >> 12) & 15) * 17);
                out[1] = uint8_t(((v >> 8) & 15) * 17);
                out[2] = uint8_t(((v >> 4) & 15) * 17);
                out[3] = uint8_t((v & 15) * 17);
                break;
            default:
                out[0] = uint8_t(((v >> 11) & 31) * 255 / 31);
                out[1] = uint8_t(((v >> 6) & 31) * 255 / 31);
                out[2] = uint8_t(((v >> 1) & 31) * 255 / 31);
                out[3] = (v & 1) ? 255 : 0;
                break;
        }
    }
    // The indices of each level follow, packed with no padding between rows
    // and each level starting on a byte; four-bit indices put the first texel
    // in the high nibble.
    size_t at = size_t(entries) * entry;
    levels->clear();
    int32_t w = width, h = height;
    for (int32_t l = 0; l <= -level; ++l) {
        const size_t texels = size_t(w) * size_t(h);
        const size_t bytes = four ? (texels + 1) / 2 : texels;
        if (at + bytes > size) return false;
        std::vector<uint8_t> rgba(texels * 4);
        for (size_t t = 0; t < texels; ++t) {
            const uint8_t b = data[at + (four ? t / 2 : t)];
            const unsigned index = four ? ((t & 1) ? (b & 15u) : (b >> 4)) : b;
            memcpy(&rgba[t * 4], palette[index], 4);
        }
        levels->push_back(std::move(rgba));
        at += bytes;
        w = w > 1 ? w / 2 : 1;
        h = h > 1 ? h / 2 : 1;
    }
    return true;
}

// See the declaration.
bool aTurnedDrawingIsGivenBack(int presents, double seconds, bool viewport_turned,
                               bool storage_turned, bool projection_turned,
                               bool note_is_the_storage) {
    if (!viewport_turned && !storage_turned && !projection_turned) return false;
    if (presents < 1) return false;
    if (presents >= 30) return true;
    return storage_turned && note_is_the_storage && seconds >= kTurnedStorageWait;
}

}  // namespace ios32

#if !TARGET_OS_IPHONE

namespace ios32 {
bool metalGlEnable(std::string* err) {
    if (err) *err = "Metal rendering is only built for iOS";
    return false;
}
bool metalGlAttachLayer(void*, std::string* err) {
    if (err) *err = "Metal rendering is only built for iOS";
    return false;
}
void metalGlDetachDrawable() {}
void metalGlNoteScaleChosen(void*, double) {}
float metalGlViewEAGLDefaultScale(void*) { return 0.0f; }
void metalGlSetRetainedBacking(bool on) { (void)on; }
void metalGlReset() {}
void metalGlLetGoOfRetiredLayers() {}
bool metalGlActive() { return false; }
const void* metalGlCurrentContext() { return nullptr; }
uint64_t metalGlSession() { return 0; }
// Nothing on this side of the #if has a GL context at all -- m32run neither
// draws nor uploads -- so "complete" is the answer that leaves the ES 1.1 shim
// choosing its textured variants exactly as it did before any of this.
bool metalGlUnitTextureHasImage(int) { return true; }
unsigned metalGlUnitTextureBaseFormat(int) { return 0x1908; /* GL_RGBA */ }
void metalGlPresent() {}
void metalGlDrawableSize(int* w, int* h) { if (w) *w = 0; if (h) *h = 0; }
void metalGlNoteDrawOrigin(uint32_t) {}
void metalGlNoteClientExtent(MetalGlClientExtent, const void*) {}
void metalGlNoteFixedFunctionMvp(const float*) {}
bool metalGlTurnedBackFrom(int*, int*, float*) { return false; }
MetalGlStats metalGlStats() { return {}; }
bool metalGlTextureFromPixelBuffer(uint32_t, void*) { return false; }
void metalGlCommitDrawn() {}
}  // namespace ios32

#else

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Metal/Metal.h>
#import <OpenGLES/EAGL.h>
#import <QuartzCore/CAMetalLayer.h>
#import <GLKit/GLKit.h>  // for Ios32GLKView, which stands in for GLKView
#include <objc/runtime.h>

#include <OpenGLES/ES2/gl.h>
#include <OpenGLES/ES2/glext.h>
// The ES 3.0 entry points this file also answers for. See the ES 3.0 block at
// the end of the file, and gl_dispatch.h for why they are routed at all.
#include <OpenGLES/ES3/gl.h>

#include <atomic>
#include <climits>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

#include "ios32/glsl_corpus.h"
#include "ios32/glsl_msl.h"
// For a PVRTC texture of a shape Metal will not make. See
// ios32_glCompressedTexImage2D.
#include "ios32/pvrtc_decode.h"
// The shader a multisample resolve is drawn with when a blit cannot make it.
// See copyByDraw.
#include "ios32/metal_resolve_copy.h"
// A texture read back whatever its storage, which glReadPixels and
// glCopyTexSubImage2D do. See readTextureRegion.
#include "ios32/metal_texture_read.h"
// For the guest's own frame rate, which the presenter needs and only the
// bridge sees the guest set. See metalGlPresent.
#include "ios32/objc_bridge.h"
// Where each committed buffer's time on the GPU goes while the launcher's
// system information is on the screen. See noteGpuTimeOf.
#include "ios32/gpu_time.h"
// Which command buffers the GPU has finished with, which is what a fence and
// an occlusion query ask.
#include "ios32/gpu_work.h"

// What a command buffer or a drawable carries so that its end is counted. See
// countLive in metal_gl/state_census.mm.
@interface Ios32MetalLiveTally : NSObject {
@public
    std::atomic<int64_t>* live_;
}
@end

@implementation Ios32MetalLiveTally
- (void)dealloc {
    if (live_) live_->fetch_sub(1, std::memory_order_relaxed);
    [super dealloc];
}
@end

namespace ios32 {
namespace {

#include "metal_gl/state_census.mm"

#include "metal_gl/record_conversions.mm"

#include "metal_gl/frame.mm"

#include "metal_gl/programs_clear_textures.mm"

#include "metal_gl/uniforms.mm"

}  // namespace

#include "metal_gl/api.mm"

}  // namespace ios32

#include "metal_gl/eagl.mm"

#include "metal_gl/entry_a_to_e.mm"

#include "metal_gl/draw.mm"

#include "metal_gl/entry_d_to_g.mm"

#include "metal_gl/entry_g_to_t.mm"

#include "metal_gl/entry_u_to_z.mm"

#include "metal_gl/es3.mm"

#endif  // TARGET_OS_IPHONE
